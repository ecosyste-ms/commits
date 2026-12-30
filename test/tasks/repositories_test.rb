require 'test_helper'
require 'rake'

class RepositoriesTaskTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('repositories:sync_invisible')
    @task = Rake::Task['repositories:sync_invisible']
    @previous = ENV['OPENDIGGER_ENABLED']
    @host = create(:host, name: 'GitHub')
    @hour = Time.utc(2026, 12, 30, 5)
    @url = 'https://gharchive.open-digger.net/2026-12-30-5.json.gz'
    @keys = [OpenDiggerSync::QUEUE, "commits:test:opendigger:#{@hour.to_i}", "commits:test:opendigger:#{(@hour + 1.hour).to_i}"]
    REDIS.del(*@keys)
    SyncRepositoryWorker.clear
  end

  teardown do
    REDIS.del(*@keys)
    SyncRepositoryWorker.clear
    ENV['OPENDIGGER_ENABLED'] = @previous
  end

  test 'the hourly task preserves the regular sweep and filters pushes to tracked default branches' do
    pending = create(:repository, :not_synced, host: @host)
    active = tracked('Org/active')
    tracked('org/current', last_synced_at: @hour + 1.hour)
    tracked('org/other', default_branch: 'Main')
    tracked('hidden/project')
    create(:hidden_owner, host: @host, login: 'Hidden')
    tracked('org/removed', status: 'not_found')
    tracked('org/elsewhere', host: create(:host))
    names = %w[org/active org/active org/current org/other hidden/project org/removed org/elsewhere org/unknown]
    request = stub_request(:get, @url).to_return(body: Zlib.gzip(names.map { |name| push(name) }.join("\n")))
    travel_to(@hour + 2.hours) do
      ENV.delete('OPENDIGGER_ENABLED')
      @task.execute
      assert_not_requested request
      assert_equal [[pending.id]], SyncRepositoryWorker.jobs.pluck('args')

      SyncRepositoryWorker.clear
      ENV['OPENDIGGER_ENABLED'] = 'true'
      assert_no_difference 'Repository.count' do
        @task.execute
      end
      assert_equal [[pending.id], [active.id, 'opendigger']], SyncRepositoryWorker.jobs.pluck('args')
    end
  end

  test 'oldest syncs go first and overflow carries forward without another push' do
    repositories = 102.times.map { |n| tracked("org/project#{n}", last_synced_at: @hour - (25 + n).hours) }
    events = repositories.each_with_index.map { |repo, n| push(repo.full_name, @hour - n.seconds) }
    events << push(repositories.last.full_name)
    request = stub_request(:get, @url).to_return(body: Zlib.gzip(events.join("\n")))
    ENV['OPENDIGGER_ENABLED'] = 'true'
    travel_to(@hour + 2.hours) { 2.times { @task.execute } }
    assert_requested request, times: 1
    ids = SyncRepositoryWorker.jobs.map { |job| job['args'].first }
    assert_equal repositories.reverse.first(100).map(&:id), ids

    repositories.last.update!(last_synced_at: @hour + 30.minutes)
    SyncRepositoryWorker.clear
    run_hour(1, push(repositories.last.full_name, @hour + 1.hour))
    assert_equal repositories.first(2).reverse.map(&:id), SyncRepositoryWorker.jobs.map { |job| job['args'].first }
  end

  test 'a push during cooldown waits until 24 hours after the previous sync' do
    repo = tracked('org/active', last_synced_at: @hour - 21.hours)
    run_hour(0, push(repo.full_name))
    assert_empty SyncRepositoryWorker.jobs
    run_hour(1)
    assert_equal [[repo.id, 'opendigger']], SyncRepositoryWorker.jobs.pluck('args')
  end

  test 'a regular sync or hidden owner invalidates pending work' do
    synced = tracked('org/synced', last_synced_at: @hour - 21.hours)
    hidden = tracked('private/project', last_synced_at: @hour - 21.hours)
    run_hour(0, push(synced.full_name), push(hidden.full_name))
    synced.update!(last_synced_at: @hour + 1.hour)
    create(:hidden_owner, host: @host, login: 'Private')
    run_hour(1)
    assert_empty SyncRepositoryWorker.jobs
    assert_equal 0, REDIS.zcard(OpenDiggerSync::QUEUE)
  end

  test 'a full backlog retains the least recently synced repositories' do
    queue = OpenDiggerSync::QUEUE
    waiting = tracked('org/waiting', last_synced_at: @hour - 3.hours)
    newer = tracked('org/newer', last_synced_at: @hour - 1.hour)
    REDIS.zadd(queue, OpenDiggerSync::QUEUE_LIMIT.times.map { |i| [(@hour - 2.hours).to_i, "queued-#{i}"] })
    run_hour(0, push(waiting.full_name), push(newer.full_name))
    assert_equal OpenDiggerSync::QUEUE_LIMIT, REDIS.zcard(queue)
    assert_equal [waiting.id.to_s], REDIS.zrange(queue, 0, 0)
    assert_nil REDIS.zscore(queue, newer.id)
  end

  def run_hour(offset, *events)
    time = @hour + offset.hours
    url = "https://gharchive.open-digger.net/#{time.to_date}-#{time.hour}.json.gz"
    stub_request(:get, url).to_return(body: Zlib.gzip(events.join("\n")))
    ENV['OPENDIGGER_ENABLED'] = 'true'
    travel_to(time + 2.hours) { @task.execute }
  end

  test 'truncated archives do not queue partial results or mark the hour complete' do
    repo = tracked('org/active')
    body = Zlib.gzip((push(repo.full_name) + "\n") * 2_000)
    stub_request(:get, @url).to_return(body: body[0...-4])
    ENV['OPENDIGGER_ENABLED'] = 'true'
    travel_to(@hour + 2.hours) { assert_raises(Zlib::Error) { @task.execute } }
    assert_empty SyncRepositoryWorker.jobs
    assert_equal 0, REDIS.zcard(OpenDiggerSync::QUEUE)
    assert_not REDIS.exists?(@keys.second)
  end

  test 'a failed enqueue releases the hour for another attempt' do
    repo = tracked('org/active')
    stub_request(:get, @url).to_return(body: Zlib.gzip(push(repo.full_name)))
    ENV['OPENDIGGER_ENABLED'] = 'true'
    SyncRepositoryWorker.expects(:perform_bulk).raises(IOError)
    travel_to(@hour + 2.hours) { assert_raises(IOError) { @task.execute } }
    assert_equal [repo.id.to_s], REDIS.zrange(OpenDiggerSync::QUEUE, 0, -1)
    assert_not REDIS.exists?(@keys.second)
  end

  def tracked(name, **attrs)
    create(:repository, host: @host, full_name: name, total_commits: 1, last_synced_at: @hour - 2.days, **attrs)
  end

  def push(name, time = @hour)
    { type: 'PushEvent', repo: { name: name }, created_at: time.iso8601,
      payload: { ref: 'refs/heads/main' } }.to_json
  end
end
