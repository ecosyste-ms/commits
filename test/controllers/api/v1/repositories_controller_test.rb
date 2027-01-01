require 'test_helper'

class ApiV1RepositoriesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @host = Host.create(name: 'GitHub', url: 'https://github.com', kind: 'github')
    @repository = @host.repositories.create(full_name: 'ecosyste-ms/repos', last_synced_at: Time.now, total_commits: 100, total_committers: 10)
  end

  def repository_paths(name)
    [
      api_v1_repositories_lookup_path(url: "https://github.com/#{name}"),
      api_v1_host_repository_path(@host, name),
      api_v1_host_repository_commits_path(@host, name),
      ping_api_v1_host_repository_path(@host, name)
    ]
  end

  test 'disabled hosts reject missing and pending syncs without creating work' do
    @host.update!(can_crawl_api: false)
    @host.repositories.create!(full_name: 'owner/pending')
    assert_no_difference ['Repository.count', 'SyncRepositoryWorker.jobs.size'] do
      %w[owner/missing Owner/Pending group/subgroup/project].each do |name|
        repository_paths(name).each do |path|
          get path
          assert_response :forbidden
          assert_equal({ 'error' => 'Crawling disabled for this host' }, response.parsed_body)
          assert_nil response.headers['Retry-After']
          assert_includes response.headers['Cache-Control'], 'no-store'
        end
      end
    end
  end

  test 'disabled hosts still serve synced data and redirect lookups but reject pings' do
    @host.update!(can_crawl_api: false)
    @repository.update!(last_synced_at: 2.days.ago)
    assert_no_difference 'SyncRepositoryWorker.jobs.size' do
      get api_v1_repositories_lookup_path(url: 'https://github.com/ECOSYSTE-MS/repos')
      assert_redirected_to api_v1_host_repository_path(@host, @repository)
      follow_redirect!
      assert_response :ok
      get api_v1_host_repository_commits_path(@host, @repository)
      assert_response :ok
      get ping_api_v1_host_repository_path(@host, @repository)
      assert_response :forbidden
    end
  end

  test 'disabled hosts still hide owners and reject malformed names' do
    @host.update!(can_crawl_api: false)
    create(:hidden_owner, host: @host, login: 'Hidden')
    @host.repositories.create!(full_name: 'hidden/pending')
    assert_no_difference ['Repository.count', 'SyncRepositoryWorker.jobs.size'] do
      %w[hidden/repo Hidden/Pending bareowner owner//repo].each do |name|
        repository_paths(name).each do |path|
          get path
          assert_response :not_found, path
        end
      end
    end
  end

  test 'list repositories for a host' do
    get api_v1_host_repositories_path(host_id: @host.name)
    assert_response :success
    assert_template 'repositories/index', file: 'repositories/index.json.jbuilder'
    
    actual_response = JSON.parse(@response.body)

    assert_equal actual_response.length, 1
  end

  test 'list repositories leaves out repositories of hidden owners' do
    @host.repositories.create!(full_name: 'hidden-owner/repo', last_synced_at: Time.now, total_commits: 10)
    Owner.create!(host: @host, login: 'hidden-owner', hidden: true)

    get api_v1_host_repositories_path(host_id: @host.name)

    assert_response :success
    assert_equal [@repository.full_name], response.parsed_body.pluck('full_name')
  end

  test 'list repositories leaves out repositories whose hidden owner login differs in case' do
    @host.repositories.create!(full_name: 'hidden-owner/repo', last_synced_at: Time.now, total_commits: 10)
    Owner.create!(host: @host, login: 'Hidden-Owner', hidden: true)

    get api_v1_host_repositories_path(host_id: @host.name)

    assert_response :success
    assert_equal [@repository.full_name], response.parsed_body.pluck('full_name')
  end

  test 'redirect uppercase host names to lowercase for repositories list' do
    get api_v1_host_repositories_path(host_id: @host.name.upcase)
    assert_response :moved_permanently
    assert_redirected_to api_v1_host_repositories_path(@host.name)
  end

  test 'redirect mixed case host names to lowercase for repositories list' do
    mixed_case_name = @host.name.split('.').map(&:capitalize).join('.')
    get api_v1_host_repositories_path(host_id: mixed_case_name)
    assert_response :moved_permanently
    assert_redirected_to api_v1_host_repositories_path(@host.name)
  end

  test 'sort repositories by an allowed field and direction' do
    smaller = @host.repositories.create!(full_name: 'ecosyste-ms/smaller', last_synced_at: 1.day.ago, total_commits: 50)

    get api_v1_host_repositories_path(host_id: @host.name, sort: 'total_commits', order: 'asc')

    assert_response :success
    assert_equal [smaller.full_name, @repository.full_name], response.parsed_body.pluck('full_name')
  end

  test 'fall back to default sorting for an unknown repository sort field' do
    smaller = @host.repositories.create!(full_name: 'ecosyste-ms/smaller', last_synced_at: 1.day.ago, total_commits: 50)

    get api_v1_host_repositories_path(host_id: @host.name, sort: 'nonexistent', order: 'asc')

    assert_response :success
    assert_equal [smaller.full_name, @repository.full_name], response.parsed_body.pluck('full_name')
  end

  test 'fall back to descending order for an invalid repository sort direction' do
    smaller = @host.repositories.create!(full_name: 'ecosyste-ms/smaller', last_synced_at: 1.day.ago, total_commits: 50)

    get api_v1_host_repositories_path(host_id: @host.name, sort: 'total_commits', order: 'sideways')

    assert_response :success
    assert_equal [@repository.full_name, smaller.full_name], response.parsed_body.pluck('full_name')
  end

  test 'get a repository for a host' do
    get api_v1_host_repository_path(host_id: @host.name, id: @repository.full_name)
    assert_response :success
    assert_template 'repositories/show', file: 'repositories/show.json.jbuilder'
    
    actual_response = JSON.parse(@response.body)

    assert_equal actual_response["full_name"], @repository.full_name
  end

  test 'get a repository includes status when sync is skipped' do
    @repository.update!(status: 'too_large')

    get api_v1_host_repository_path(host_id: @host.name, id: @repository.full_name)

    assert_response :success
    assert_equal 'too_large', JSON.parse(@response.body)['status']
  end

  test 'get a repository returns accepted while it is pending' do
    repository = @host.repositories.create!(full_name: 'owner/pending-repo')

    get api_v1_host_repository_path(host_id: @host.name, id: repository.full_name)

    assert_response :accepted
    response_json = JSON.parse(response.body)
    assert_equal 'pending', response_json['status']
    assert_equal api_v1_host_repository_url(@host, repository), response_json['repository_url']
    assert_equal '60', response.headers['Retry-After']
  end

  test 'redirect uppercase host names to lowercase for repository show' do
    get api_v1_host_repository_path(host_id: @host.name.upcase, id: @repository.full_name)
    assert_response :moved_permanently
    assert_redirected_to api_v1_host_repository_path(@host.name, @repository.full_name)
  end

  test 'redirect mixed case host names to lowercase for repository show' do
    mixed_case_name = @host.name.split('.').map(&:capitalize).join('.')
    get api_v1_host_repository_path(host_id: mixed_case_name, id: @repository.full_name)
    assert_response :moved_permanently
    assert_redirected_to api_v1_host_repository_path(@host.name, @repository.full_name)
  end

  test 'lookup a repository for a host' do
    get api_v1_repositories_lookup_path(url: 'https://github.com/ecosyste-ms/repos/')
    assert_response :redirect
  end

  test 'lookup skips malformed host URLs and rejects partial domain matches' do
    create(:host, url: 'https://broken.example.org:bad')
    create(:host, url: 'https://broken.example.org.invalid')

    get api_v1_repositories_lookup_path(url: 'https://broken.example.org/owner/repo')
    assert_response :not_found

    get api_v1_repositories_lookup_path(url: 'https://github.com/ecosyste-ms/repos')
    assert_redirected_to api_v1_host_repository_path(@host, @repository)
  end

  test 'lookup sees a domain change made outside the current process' do
    path = api_v1_repositories_lookup_path(url: 'https://github.com/ecosyste-ms/repos')
    get path
    assert_response :redirect

    @host.update_column(:url, 'https://new.example.org:8443/git')
    get path
    assert_response :not_found

    assert_no_queries_match(/FROM "hosts"(?! WHERE)/) do
      get api_v1_repositories_lookup_path(url: 'https://new.example.org/ecosyste-ms/repos')
    end
    assert_redirected_to api_v1_host_repository_path(@host, @repository)
  end

  test 'lookup returns accepted for a repository that has not synced' do
    repository = @host.repositories.create!(full_name: 'owner/pending-repo')
    SyncRepositoryWorker.expects(:perform_async).with(repository.id).returns('job-id')

    get api_v1_repositories_lookup_path(url: 'https://github.com/owner/pending-repo')

    assert_response :accepted
    response_json = JSON.parse(response.body)
    assert_equal 'pending', response_json['status']
    assert_equal api_v1_host_repository_url(@host, repository), response_json['repository_url']
    assert_equal api_v1_host_repository_commits_url(@host, repository), response_json['commits_url']
    assert_equal '60', response.headers['Retry-After']
    assert_includes response.headers['Cache-Control'], 'no-store'
  end

  test 'lookup creates an unknown repository and returns accepted' do
    SyncRepositoryWorker.expects(:perform_async).with(kind_of(Integer)).returns('job-id')

    get api_v1_repositories_lookup_path(url: 'https://github.com/owner/new-repo')

    assert_response :accepted
    repository = @host.repositories.find_by!(full_name: 'owner/new-repo')
    assert_equal api_v1_host_repository_url(@host, repository), JSON.parse(response.body)['repository_url']
  end

  test 'lookup a repository using git@ SSH format' do
    get api_v1_repositories_lookup_path(url: 'git@github.com:ecosyste-ms/repos.git')
    assert_response :redirect
  end

  test 'lookup handles malformed SSH URL without colon' do
    get api_v1_repositories_lookup_path(url: 'git@github.com')
    assert_response :not_found
  end

  test 'lookup handles malformed SSH URL with empty path' do
    get api_v1_repositories_lookup_path(url: 'git@github.com:')
    assert_response :not_found
  end

  test 'get a repository with hidden owner returns 404' do
    Owner.create!(host: @host, login: 'ecosyste-ms', hidden: true)
    get api_v1_host_repository_path(host_id: @host.name, id: @repository.full_name)
    assert_response :not_found
  end

  test 'get a repository whose hidden owner login differs in case returns 404' do
    Owner.create!(host: @host, login: 'Ecosyste-MS', hidden: true)
    get api_v1_host_repository_path(host_id: @host.name, id: @repository.full_name)
    assert_response :not_found
  end

  test 'lookup a repository whose hidden owner login differs in case returns 404' do
    Owner.create!(host: @host, login: 'Ecosyste-MS', hidden: true)
    SyncRepositoryWorker.expects(:perform_async).never

    get api_v1_repositories_lookup_path(url: 'https://github.com/ecosyste-ms/repos/')
    assert_response :not_found
  end

  test 'lookup a repository with hidden owner returns 404' do
    Owner.create!(host: @host, login: 'ecosyste-ms', hidden: true)
    get api_v1_repositories_lookup_path(url: 'https://github.com/ecosyste-ms/repos/')
    assert_response :not_found
  end

  test 'lookup does not create a repository for a hidden owner' do
    Owner.create!(host: @host, login: 'hidden-owner', hidden: true)
    SyncRepositoryWorker.expects(:perform_async).never

    assert_no_difference -> { @host.repositories.count } do
      get api_v1_repositories_lookup_path(url: 'https://github.com/hidden-owner/new-repo')
    end

    assert_response :not_found
  end

  test 'API hides committers where hidden is true' do
    repo = create(:repository, :with_commits, host: @host, full_name: 'test/repo')

    # Create committer records matching the JSON data
    hidden_committer = create(:committer, host: @host, login: "johndoe", emails: ["john@example.com"], hidden: true)
    visible_committer = create(:committer, host: @host, login: "janesmith", emails: ["jane@example.com"], hidden: false)

    # Create contributions
    create(:contribution, repository: repo, committer: hidden_committer, commit_count: 150)
    create(:contribution, repository: repo, committer: visible_committer, commit_count: 100)

    get api_v1_host_repository_path(host_id: @host.name, id: repo.full_name)
    assert_response :success

    actual_response = JSON.parse(@response.body)

    # Check that hidden committer is not in the response
    assert_not_includes actual_response['committers'].map { |c| c['login'] }, "johndoe"
    # Check that visible committer is in the response
    assert_includes actual_response['committers'].map { |c| c['login'] }, "janesmith"
  end

  test 'API hides committers by email when login is not present' do
    repo = create(:repository, :with_commits, host: @host, full_name: 'test/repo2')

    # Create a committer without login
    hidden_committer = create(:committer, host: @host, login: nil, emails: ["john@example.com"], hidden: true)
    create(:contribution, repository: repo, committer: hidden_committer, commit_count: 150)

    get api_v1_host_repository_path(host_id: @host.name, id: repo.full_name)
    assert_response :success

    actual_response = JSON.parse(@response.body)

    # Check that hidden committer is not in the response
    assert_not_includes actual_response['committers'].map { |c| c['email'] }, "john@example.com"
  end

  test 'API hides past year committers where hidden is true' do
    repo = create(:repository, :with_past_year_commits, host: @host, full_name: 'test/repo3')

    # Create committer records matching the JSON data
    hidden_committer = create(:committer, host: @host, login: "johndoe", emails: ["john@example.com"], hidden: true)
    visible_committer = create(:committer, host: @host, login: "janesmith", emails: ["jane@example.com"], hidden: false)

    # Create contributions
    create(:contribution, repository: repo, committer: hidden_committer, commit_count: 80)
    create(:contribution, repository: repo, committer: visible_committer, commit_count: 60)

    get api_v1_host_repository_path(host_id: @host.name, id: repo.full_name)
    assert_response :success

    actual_response = JSON.parse(@response.body)

    # Check that hidden committer is not in the response
    assert_not_includes actual_response['past_year_committers'].map { |c| c['login'] }, "johndoe"
    # Check that visible committer is in the response
    assert_includes actual_response['past_year_committers'].map { |c| c['login'] }, "janesmith"
  end

  test 'ping does not create a repository for a hidden owner' do
    Owner.create!(host: @host, login: 'hidden-owner', hidden: true)
    SyncRepositoryWorker.expects(:perform_async).never

    assert_no_difference -> { @host.repositories.count } do
      get ping_api_v1_host_repository_path(host_id: @host.name, id: 'Hidden-Owner/new-repo')
    end

    assert_response :not_found
  end

  test 'ping with malformed full_name returns 404 and creates nothing' do
    assert_no_difference 'Repository.count' do
      get ping_api_v1_host_repository_path(host_id: @host.name, id: 'bareowner')
    end
    assert_response :not_found
  end
end
