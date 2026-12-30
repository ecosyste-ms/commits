require 'test_helper'

class SyncRepositoryWorkerTest < ActiveSupport::TestCase
  test 'push jobs skip an unchanged or unavailable remote HEAD' do
    repository = create(:repository, :with_commits, last_synced_commit: 'a' * 40)
    Repository.stubs(:find_by_id).with(repository.id).returns(repository)
    repository.stubs(:sync_details)
    repository.expects(:fetch_head_sha).twice.returns(repository.last_synced_commit, nil)
    repository.expects(:clone_repository).never
    2.times { SyncRepositoryWorker.new.perform(repository.id, 'opendigger') }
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
