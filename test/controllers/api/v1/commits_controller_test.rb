require 'test_helper'

class ApiV1CommitsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @host = Host.create(name: 'GitHub', url: 'https://github.com', kind: 'github')
    @repository = @host.repositories.create(full_name: 'ecosyste-ms/repos', last_synced_at: Time.now, total_commits: 100, total_committers: 10)
    @commit = @repository.commits.create(sha: '1234567890', timestamp: Time.now, author: 'author', message: 'message')
  end

  test 'list commits for a repository' do
    get api_v1_host_repository_commits_path(host_id: @host.name, repository_id: @repository.full_name)
    assert_response :success
    assert_template 'commits/index', file: 'commits/index.json.jbuilder'
    
    actual_response = JSON.parse(@response.body)

    assert_equal actual_response.length, 1
  end

  test 'sort commits by an allowed field and direction' do
    older_commit = @repository.commits.create!(
      sha: 'older',
      timestamp: 1.day.ago,
      author: 'author',
      message: 'older message'
    )

    get api_v1_host_repository_commits_path(
      host_id: @host.name,
      repository_id: @repository.full_name,
      sort: 'timestamp',
      order: 'asc'
    )

    assert_response :success
    assert_equal [older_commit.sha, @commit.sha], response.parsed_body.pluck('sha')
  end

  test 'fall back to default sorting for a malformed sort parameter' do
    older_commit = @repository.commits.create!(
      sha: 'older',
      timestamp: 1.day.ago,
      author: 'author',
      message: 'older message'
    )
    path = api_v1_host_repository_commits_path(host_id: @host.name, repository_id: @repository.full_name)

    get "#{path}?sort=timestamp%26order=asc"

    assert_response :success
    assert_equal [@commit.sha, older_commit.sha], response.parsed_body.pluck('sha')
  end

  test 'fall back to descending order for an invalid direction' do
    older_commit = @repository.commits.create!(
      sha: 'older',
      timestamp: 1.day.ago,
      author: 'author',
      message: 'older message'
    )

    get api_v1_host_repository_commits_path(
      host_id: @host.name,
      repository_id: @repository.full_name,
      sort: 'timestamp',
      order: 'sideways'
    )

    assert_response :success
    assert_equal [@commit.sha, older_commit.sha], response.parsed_body.pluck('sha')
  end

  test 'disabled hosts do not expose commits for legacy invalid names' do
    @host.update!(can_crawl_api: false)
    @repository.update_columns(full_name: 'owner/bad:name', status: 'invalid')
    get api_v1_host_repository_commits_path(@host, @repository)
    assert_response :not_found
  end

  test 'disabled hosts preserve terminal responses for valid repository names' do
    @host.update!(can_crawl_api: false)
    repository = @host.repositories.create!(full_name: 'owner/gone', status: 'not_found')
    assert_no_difference 'SyncRepositoryWorker.jobs.size' do
      get api_v1_host_repository_commits_path(@host, repository)
      assert_response :ok
      assert_empty response.parsed_body
    end
  end

  test 'an unknown crawl policy still allows a pending sync' do
    @host.update!(can_crawl_api: nil)
    repository = @host.repositories.create!(full_name: 'owner/pending')
    SyncRepositoryWorker.expects(:perform_async).with(repository.id)
    get api_v1_host_repository_commits_path(@host, repository)
    assert_response :accepted
    assert_equal '60', response.headers['Retry-After']
  end

  test 'return accepted and start syncing for an unknown repository' do
    SyncRepositoryWorker.expects(:perform_async).with(kind_of(Integer)).returns('job-id')

    get api_v1_host_repository_commits_path(host_id: @host.name, repository_id: 'owner/new-repo')

    assert_response :accepted
    repository = @host.repositories.find_by!(full_name: 'owner/new-repo')
    response_json = JSON.parse(response.body)
    assert_equal 'pending', response_json['status']
    assert_equal api_v1_host_repository_url(@host, repository), response_json['repository_url']
    assert_equal api_v1_host_repository_commits_url(@host, repository), response_json['commits_url']
    assert_equal '60', response.headers['Retry-After']
    assert_includes response.headers['Cache-Control'], 'no-store'
  end

  test 'return accepted for an existing repository that has not synced' do
    repository = @host.repositories.create!(full_name: 'owner/pending-repo')
    SyncRepositoryWorker.expects(:perform_async).with(repository.id).returns('job-id')

    get api_v1_host_repository_commits_path(host_id: @host.name, repository_id: repository.full_name)

    assert_response :accepted
    assert_equal 'pending', JSON.parse(response.body)['status']
  end

  test 'return success for a synced repository with no commits' do
    repository = @host.repositories.create!(
      full_name: 'owner/empty-repo',
      last_synced_at: Time.current,
      total_commits: 0,
      total_committers: 0
    )

    get api_v1_host_repository_commits_path(host_id: @host.name, repository_id: repository.full_name)

    assert_response :success
    assert_equal [], JSON.parse(response.body)
  end

  test 'do not create a repository for a hidden owner' do
    Owner.create!(host: @host, login: 'hidden-owner', hidden: true)
    SyncRepositoryWorker.expects(:perform_async).never

    assert_no_difference -> { @host.repositories.count } do
      get api_v1_host_repository_commits_path(
        host_id: @host.name,
        repository_id: 'hidden-owner/private-repo'
      )
    end

    assert_response :not_found
  end

  test 'do not create a repository for an incomplete repository path' do
    SyncRepositoryWorker.expects(:perform_async).never

    assert_no_difference -> { @host.repositories.count } do
      get api_v1_host_repository_commits_path(
        host_id: @host.name,
        repository_id: 'owner'
      )
    end

    assert_response :not_found
  end

  test 'redirect uppercase host names to lowercase' do
    get api_v1_host_repository_commits_path(host_id: @host.name.upcase, repository_id: @repository.full_name)
    assert_response :moved_permanently
    assert_redirected_to api_v1_host_repository_commits_path(@host.name, @repository.full_name)
  end

  test 'redirect mixed case host names to lowercase' do
    mixed_case_name = @host.name.split('.').map(&:capitalize).join('.')
    get api_v1_host_repository_commits_path(host_id: mixed_case_name, repository_id: @repository.full_name)
    assert_response :moved_permanently
    assert_redirected_to api_v1_host_repository_commits_path(@host.name, @repository.full_name)
  end

  test 'search lists every repository that contains a commit' do
    sha = 'f2f225f297b99fbee3d9f51255d41f601fc40aff'
    codeberg = Host.create!(name: 'Codeberg', url: 'https://codeberg.org', kind: 'forgejo')
    mirror = codeberg.repositories.create!(full_name: 'mirrors/repos', last_synced_at: Time.now, total_commits: 100)
    @repository.commits.create!(sha: sha, timestamp: 1.day.ago, author: 'author', message: 'fix')
    mirror.commits.create!(sha: sha, timestamp: 1.day.ago, author: 'author', message: 'fix')

    get api_v1_commits_search_path(sha: sha)

    assert_response :success
    assert_template 'commits/search', file: 'commits/search.json.jbuilder'
    results = response.parsed_body
    assert_equal [sha, sha], results.pluck('sha')
    assert_equal [@repository.full_name, mirror.full_name], results.map { |commit| commit['repository']['full_name'] }
    assert_equal "https://codeberg.org/mirrors/repos/commit/#{sha}", results.last['html_url']
    assert_equal 'https://codeberg.org/mirrors/repos', results.last['repository']['html_url']
    assert_equal api_v1_host_repository_url(codeberg, mirror), results.last['repository']['repository_url']
  end

  test 'search matches a SHA given in upper case' do
    sha = 'f2f225f297b99fbee3d9f51255d41f601fc40aff'
    @repository.commits.create!(sha: sha, timestamp: Time.now, author: 'author', message: 'fix')

    get api_v1_commits_search_path(sha: sha.upcase)

    assert_response :success
    assert_equal [sha], response.parsed_body.pluck('sha')
  end

  test 'search leaves out repositories of hidden owners' do
    sha = 'f2f225f297b99fbee3d9f51255d41f601fc40aff'
    hidden = @host.repositories.create!(full_name: 'hidden-owner/repos', last_synced_at: Time.now, total_commits: 10)
    Owner.create!(host: @host, login: 'Hidden-Owner', hidden: true)
    @repository.commits.create!(sha: sha, timestamp: Time.now, author: 'author', message: 'fix')
    hidden.commits.create!(sha: sha, timestamp: Time.now, author: 'author', message: 'fix')

    get api_v1_commits_search_path(sha: sha)

    assert_response :success
    assert_equal [@repository.full_name], response.parsed_body.map { |commit| commit['repository']['full_name'] }
  end

  test 'search returns an empty list for a commit that is not stored' do
    get api_v1_commits_search_path(sha: 'a' * 64)

    assert_response :success
    assert_equal [], response.parsed_body
  end

  test 'search rejects a missing or abbreviated SHA' do
    [nil, 'f2f225f', 'g' * 40].each do |sha|
      get api_v1_commits_search_path(sha: sha)

      assert_response :bad_request
      assert_equal 'sha must be a full 40 or 64 character commit SHA', response.parsed_body['error']
    end
  end

  test 'search etag changes when a matching repository changes' do
    sha = 'f2f225f297b99fbee3d9f51255d41f601fc40aff'
    @repository.commits.create!(sha: sha, timestamp: Time.now, author: 'author', message: 'fix')

    get api_v1_commits_search_path(sha: sha)
    etag = response.headers['ETag']
    assert etag.present?

    get api_v1_commits_search_path(sha: sha), headers: { 'HTTP_IF_NONE_MATCH' => etag }
    assert_response :not_modified

    @repository.update!(fork: true)

    get api_v1_commits_search_path(sha: sha), headers: { 'HTTP_IF_NONE_MATCH' => etag }
    assert_response :success
    assert_equal [true], response.parsed_body.map { |commit| commit['repository']['fork'] }
  end
end
