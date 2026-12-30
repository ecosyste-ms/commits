class OpenDiggerSync
  QUEUE = "commits:#{Rails.env}:opendigger:pending"
  QUEUE_LIMIT = 10_000
  HOURLY_LIMIT = 100

  def initialize(hour)
    @hour = hour.utc.beginning_of_hour
    @key = "commits:#{Rails.env}:opendigger:#{@hour.to_i}"
    @repositories = Host.find_by_name!('GitHub').repositories.visible.owner_visible
  end

  def run
    return if REDIS.exists?(@key)

    candidates = matching_repositories
    return unless REDIS.set(@key, '1', nx: true, ex: 1.day.to_i)

    begin
      candidates.each_slice(2_000) do |entries|
        REDIS.zadd(QUEUE, entries.map { |id, synced| [synced, id] })
      end
      REDIS.zremrangebyrank(QUEUE, QUEUE_LIMIT, -1)
      enqueue_oldest
    rescue StandardError
      REDIS.del(@key)
      raise
    end
  end

  def matching_repositories
    candidates = {}
    OpenDiggerPushes.each(@hour).each_slice(2_000) do |batch|
      matches = @repositories.where('lower(full_name) IN (?)', batch.map(&:first).uniq)
      tracked = matches.pluck(:id, :full_name, :default_branch, :last_synced_at).to_h do |id, name, branch, synced|
        [[name.downcase, branch], [id, synced]]
      end
      batch.each do |name, branch, pushed|
        id, synced = tracked[[name, branch]]
        candidates[id] = synced.to_f if id && pushed > synced
      end
    end
    candidates
  end

  def enqueue_oldest
    jobs = []
    cutoff = 24.hours.ago.to_f
    offset = 0
    consumed = []
    while jobs.size < HOURLY_LIMIT
      entries = REDIS.zrangebyscore(QUEUE, '-inf', cutoff, with_scores: true, limit: [offset, HOURLY_LIMIT])
      break if entries.empty?

      # A regular sync may have overtaken a queued push.
      current = @repositories.where(id: entries.map(&:first)).pluck(:id, :last_synced_at).to_h
      entries.each do |member, score|
        id = member.to_i
        consumed << member
        jobs << [id, 'opendigger'] if current[id]&.to_f == score
        break if jobs.size == HOURLY_LIMIT
      end
      offset += entries.size
      break if entries.size < HOURLY_LIMIT
    end

    SyncRepositoryWorker.perform_bulk(jobs) if jobs.any?
    REDIS.zrem(QUEUE, consumed) if consumed.any?
  end
end
