class SyncRepositoryWorker
  include Sidekiq::Worker
  sidekiq_options lock: :until_executed, lock_expiration: 1.day.to_i

  def self.lock_args(args)
    args.first(1)
  end

  def perform(repository_id, source = nil)
    Repository.find_by_id(repository_id)&.sync_all(pushed: source == 'opendigger')
  end
end
