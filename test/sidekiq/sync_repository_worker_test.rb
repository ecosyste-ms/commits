require 'test_helper'

class SyncRepositoryWorkerTest < ActiveSupport::TestCase
  test 'disabled hosts skip new syncs and jobs queued before the policy changed' do
    repo = create(:repository, :with_commits)
    repo.host.update!(can_crawl_api: false)
    Repository.any_instance.expects(:git_command).never

    assert_no_difference 'SyncRepositoryWorker.jobs.size' do
      repo.sync_async
      SyncRepositoryWorker.new.perform(repo.id)
      SyncRepositoryWorker.new.perform(repo.id, 'opendigger')
    end
    assert_not_requested :get, /.*/
    assert_equal repo.last_synced_at, Repository.find(repo.id).last_synced_at
  end

  test 'a denial returned by Repos stops an OpenDigger job before ls-remote' do
    repo = create(:repository, :with_commits)
    lookup = stub_request(:get, repo.repos_api_url).to_return(
      body: { host: { can_crawl_api: false } }.to_json, headers: { 'Content-Type' => 'application/json' }
    )
    Repository.any_instance.expects(:git_command).never

    SyncRepositoryWorker.new.perform(repo.id, 'opendigger')

    assert_requested lookup
    assert_equal repo.last_synced_at, Repository.find(repo.id).last_synced_at
  end

  test 'a matching Repos denial excludes the host from subsequent syncs' do
    repo = create(:repository, :with_commits)
    sibling = create(:repository, host: repo.host)
    lookup = stub_request(:get, repo.repos_api_url).to_return(
      body: { host: { name: repo.host.name.upcase, can_crawl_api: false } }.to_json,
      headers: { 'Content-Type' => 'application/json' }
    )
    Repository.any_instance.expects(:git_command).never

    SyncRepositoryWorker.new.perform(repo.id)
    assert_equal false, repo.host.reload.can_crawl_api
    SyncRepositoryWorker.new.perform(sibling.id)
    assert_requested lookup, times: 1
    assert_equal repo.last_synced_at, repo.reload.last_synced_at
  end

  test 'a denial for another host cannot disable the local host' do
    repo = create(:repository, :with_commits)
    stub_request(:get, repo.repos_api_url).to_return(
      body: { host: { name: 'other', can_crawl_api: false } }.to_json,
      headers: { 'Content-Type' => 'application/json' }
    )
    Repository.any_instance.expects(:git_command).never

    SyncRepositoryWorker.new.perform(repo.id)
    assert repo.host.reload.can_crawl_api
  end

  test 'push jobs skip unchanged HEADs and let Sidekiq retry failed lookups without cloning' do
    repository = create(:repository, :with_commits, last_synced_commit: 'a' * 40, stored_commits_sha: 'a' * 40)
    Repository.stubs(:find_by_id).with(repository.id).returns(repository)
    repository.stubs(:sync_details)
    repository.expects(:git_command).with('ls-remote', repository.git_clone_url, 'HEAD').twice
      .returns(["#{repository.last_synced_commit}\tHEAD\n", '', stub(success?: true)],
               ['', 'connection timed out', stub(success?: false)])
    repository.expects(:clone_repository).never
    SyncRepositoryWorker.new.perform(repository.id, 'opendigger')
    assert_raises(Repository::TransientCloneError) do
      SyncRepositoryWorker.new.perform(repository.id, 'opendigger')
    end
  end

  test 'push jobs clone when the live HEAD has changed' do
    repository = create(:repository, :with_commits, last_synced_commit: 'a' * 40)
    Repository.stubs(:find_by_id).with(repository.id).returns(repository)
    repository.stubs(:sync_details)
    repository.expects(:fetch_head_sha).returns('b' * 40)
    repository.expects(:clone_repository).raises(Repository::TransientCloneError)
    assert_raises(Repository::TransientCloneError) do
      SyncRepositoryWorker.new.perform(repository.id, 'opendigger')
    end
  end

  test 'allows transient clone errors to reach Sidekiq' do
    repository = create(:repository)
    Repository.expects(:find_by_id).with(repository.id).returns(repository)
    repository.expects(:sync_all).raises(
      Repository::TransientCloneError,
      'Failed to clone owner/repository: HTTP 401'
    )

    assert_raises(Repository::TransientCloneError) do
      SyncRepositoryWorker.new.perform(repository.id)
    end
  end
end
