class OpenDiggerSync
  QUEUE = "commits:#{Rails.env}:opendigger:pending"
  FAILED = "commits:#{Rails.env}:opendigger:failed"
  QUEUE_LIMIT = 10_000
  HOURLY_LIMIT = 100

  def initialize(hour)
    @hour = hour.utc.beginning_of_hour
    @key = "commits:#{Rails.env}:opendigger:#{@hour.to_i}"
    @host = Host.find_by_name!('GitHub')
    @repositories = @host.repositories.visible.owner_visible
  end

  def run
    return if @host.can_crawl_api == false
    return if REDIS.exists?(@key)

    candidates = read_hour(@hour)
    return unless REDIS.set(@key, '1', nx: true, ex: 1.day.to_i)

    begin
      replay = failed_hour
      recovered = retry_hour(replay) if replay
      candidates.merge!(recovered) if recovered
      candidates.each_slice(2_000) do |entries|
        REDIS.zadd(QUEUE, entries.map { |id, synced| [synced, id] })
      end
      remove_stale
      REDIS.zremrangebyrank(QUEUE, QUEUE_LIMIT, -1)
      REDIS.hdel(FAILED, replay.to_i) if recovered
      REDIS.hdel(FAILED, @hour.to_i)
      enqueue_oldest
    rescue StandardError
      REDIS.del(@key)
      raise
    end
  end

  def failed_hour
    failures = REDIS.hgetall(FAILED)
    expired = failures.keys.select { |time| time.to_i < (@hour - 24.hours).to_i }
    REDIS.hdel(FAILED, *expired) if expired.any?
    remaining = failures.except(*expired, @hour.to_i.to_s)
    time, = remaining.min_by { |_, attempted| attempted.to_i }
    Time.at(time.to_i).utc if time
  end

  def retry_hour(hour)
    read_hour(hour)
  rescue StandardError => e
    Rails.logger.warn "OpenDigger retry failed for #{hour}: #{e.message}"
    nil
  end

  def read_hour(hour)
    candidates = {}
    OpenDiggerPushes.each(hour).each_slice(2_000) do |batch|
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
  rescue StandardError
    REDIS.hset(FAILED, hour.to_i, @hour.to_i)
    REDIS.expire(FAILED, 1.day.to_i)
    raise
  end

  def remove_stale
    REDIS.zrange(QUEUE, 0, -1, with_scores: true).each_slice(2_000) do |entries|
      current = @repositories.where(id: entries.map(&:first)).pluck(:id, :last_synced_at).to_h
      stale = entries.filter_map { |member, score| member unless current[member.to_i]&.to_f == score }
      REDIS.zrem(QUEUE, stale) if stale.any?
    end
  end

  def enqueue_oldest
    ids = REDIS.zrangebyscore(QUEUE, '-inf', 24.hours.ago.to_f, limit: [0, HOURLY_LIMIT])
    return if ids.empty?

    SyncRepositoryWorker.perform_bulk(ids.map { |id| [id.to_i, 'opendigger'] })
    REDIS.zrem(QUEUE, ids)
  end
end
