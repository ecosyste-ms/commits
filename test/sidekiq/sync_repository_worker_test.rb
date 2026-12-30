require 'test_helper'

class SyncRepositoryWorkerTest < ActiveSupport::TestCase
  test 'push jobs skip unchanged HEADs and let Sidekiq retry failed lookups without cloning' do
    repository = create(:repository, :with_commits, last_synced_commit: 'a' * 40)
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
