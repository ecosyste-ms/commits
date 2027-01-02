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

  test 'masks a hidden committer whose stored commits were never scrubbed' do
    @commit.update_columns(author: 'Hide <hide@example.com>', committer: 'Keep <keep@example.com>')
    path = api_v1_host_repository_commits_path(host_id: @host.name, repository_id: @repository.full_name)

    get path
    assert_equal 'Hide <hide@example.com>', response.parsed_body.first['author']
    etag = response.headers['ETag']

    @host.committers.create!(emails: ['hide@example.com'], hidden: true)
    get path, headers: { 'If-None-Match' => etag }

    assert_response :success
    assert_equal 'redacted <redacted>', response.parsed_body.first['author']
    assert_equal 'Keep <keep@example.com>', response.parsed_body.first['committer']
    assert_equal 'Hide <hide@example.com>', @commit.reload.author
  end

  test 'masks and scrubs a hidden address recorded with different capitalisation' do
    @commit.update_columns(author: 'Hide <hide@EXAMPLE.com>', committer: 'Hide <Hide@example.com>')
    @host.committers.create!(emails: ['hide@example.com'], hidden: true)

    get api_v1_host_repository_commits_path(host_id: @host.name, repository_id: @repository.full_name)
    assert_equal ['redacted <redacted>'] * 2, response.parsed_body.first.values_at('author', 'committer')

    assert_equal 1, @host.scrub_hidden_commits
    assert_equal ['redacted <redacted>'] * 2, @commit.reload.values_at(:author, :committer)
  end

  test 'a date-only revalidation sees a committer hidden in the same second as the last update' do
    now = Time.current.change(usec: 0)
    @commit.update_columns(author: 'Hide <hide@example.com>', updated_at: now)
    path = api_v1_host_repository_commits_path(host_id: @host.name, repository_id: @repository.full_name)

    get path
    last_modified = response.headers['Last-Modified']
    assert_not_nil last_modified

    get path, headers: { 'If-Modified-Since' => last_modified }
    assert_response :not_modified

    @host.committers.create!(emails: ['hide@example.com'], hidden: true, updated_at: now)
    get path, headers: { 'If-Modified-Since' => last_modified }

    assert_response :success
    assert_equal 'redacted <redacted>', response.parsed_body.first['author']
    assert_nil response.headers['Last-Modified']
  end

  test 'sorts by the identity shown, not the one a mask hides' do
    @commit.update_columns(author: 'Alice <hide@example.com>')
    @repository.commits.create!(sha: 'bob', timestamp: Time.now, author: 'Bob <bob@example.com>', message: 'message')
    @host.committers.create!(emails: ['hide@example.com'], hidden: true)

    get api_v1_host_repository_commits_path(host_id: @host.name, repository_id: @repository.full_name, sort: 'author', order: 'asc')

    assert_equal ['Bob <bob@example.com>', 'redacted <redacted>'], response.parsed_body.pluck('author')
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
end
