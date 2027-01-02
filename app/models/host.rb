class Host < ApplicationRecord
  has_many :repositories
  has_many :committers
  has_many :owners

  validates :name, presence: true, uniqueness: { case_sensitive: false }
  validates :url, presence: true
  validates :kind, presence: true

  scope :visible, -> { where('repositories_count > 0 AND commits_count > 0') }
  scope :indexable, -> { where(online: true, can_crawl_api: true) }

  def self.find_by_name(name)
    return nil if name.blank?
    host = Host.find_by('lower(name) = ?', name.downcase)
    host = Host.find_by_domain(name) if host.nil?
    host
  end

  def self.find_by_name!(name)
    host = find_by_name(name)
    raise ActiveRecord::RecordNotFound if host.nil?
    host
  end

  def self.find_by_domain(domain)
    return if domain.blank?

    where('strpos(url, ?) > 0', domain).find do |host|
      host.domain == domain
    rescue Addressable::URI::InvalidURIError
      false
    end
  end

  def to_s
    name
  end

  def to_param
    name
  end

  def domain
    Addressable::URI.parse(url).host
  end

  def display_kind?
    return false if name.split('.').length == 2 && name.split('.').first.downcase == kind
    name.downcase != kind
  end

  def online?
    online
  end

  def can_be_indexed?
    online? && can_crawl_api?
  end

  def status_display
    return 'Online' if online?
    return 'Offline' unless online?
    status&.humanize || 'Unknown'
  end

  def owner_hidden?(login)
    return false if login.blank?
    owners.where(hidden: true).where('lower(login) = ?', login.downcase).exists?
  end

  def hidden_committer_emails
    committers.where(hidden: true).pluck(:emails).flatten.compact.map(&:downcase).to_set
  end

  # Reads every stored commit, so it also reaches rows the per-committer scrub cannot find.
  def scrub_hidden_commits(batch_size: 5_000_000)
    emails = hidden_committer_emails
    total = 0
    return total if emails.empty?

    last_id = Commit.maximum(:id).to_i
    (1..last_id).step(batch_size) do |first_id|
      total += Commit.where(id: first_id...(first_id + batch_size), repository_id: repositories.select(:id))
                     .redact_identities(emails)
      yield [first_id + batch_size - 1, last_id].min, last_id, total if block_given?
    end
    total
  end

  def sync_repository_async(full_name, remote_ip = '0.0.0.0')
    return nil if owner_hidden?(full_name.split('/').first)
    repo = Repository.find_or_create_from_host(self, full_name)
    repo.sync_async(remote_ip) if repo
    repo
  end

  def sync_recently_updated_repositories_async
    return nil unless can_be_indexed?
    
    conn = Faraday.new('https://repos.ecosyste.ms') do |f|
      f.request :json
      f.request :retry
      f.response :json
      f.headers['User-Agent'] = 'commits.ecosyste.ms'
      f.headers['X-API-Key'] = ENV['ECOSYSTEMS_API_KEY'] if ENV['ECOSYSTEMS_API_KEY']
    end
    
    response = conn.get('/api/v1/hosts/' + name + '/repositories')
    return nil unless response.success?
    json = response.body

    json.each do |repo|
      puts "syncing #{repo['full_name']}"
      sync_repository_async(repo['full_name'])
    end
  end 

  def self.update_counts
    Host.all.each(&:update_counts)
  end

  def update_counts
    self.repositories_count = repositories.visible.count
    self.commits_count = repositories.visible.sum(:total_commits)
    self.contributors_count = repositories.visible.sum(:total_committers)
    self.owners_count = repositories.visible.count('distinct owner')
    self.committers_count = committers.count
    save
  end

  def self.update_owner_counts
    Host.all.each(&:update_owner_counts)
  end

  def update_owner_counts
    started_at = self.class.connection.select_value('SELECT clock_timestamp()')
    self.class.connection.exec_query(<<~SQL.squish, 'Host#update_owner_counts', [id])
      INSERT INTO owners (host_id, login, repositories_count, created_at, updated_at)
      SELECT $1, owner, COUNT(*), clock_timestamp(), clock_timestamp()
      FROM repositories
      WHERE host_id = $1
        AND status IS NULL
        AND last_synced_at IS NOT NULL
        AND total_commits IS NOT NULL
        AND owner IS NOT NULL
      GROUP BY owner
      ON CONFLICT (host_id, login) DO UPDATE
        SET repositories_count = EXCLUDED.repositories_count,
            updated_at = EXCLUDED.updated_at
    SQL
    owners.where('repositories_count > 0 AND updated_at < ?', started_at).update_all(repositories_count: 0)
  end

  def self.sync_all
    conn = Faraday.new('https://repos.ecosyste.ms') do |f|
      f.request :json
      f.request :retry
      f.response :json
      f.headers['User-Agent'] = 'commits.ecosyste.ms'
      f.headers['X-API-Key'] = ENV['ECOSYSTEMS_API_KEY'] if ENV['ECOSYSTEMS_API_KEY']
    end
    
    response = conn.get('/api/v1/hosts')
    return nil unless response.success?
    json = response.body

    json.each do |host|
      Host.find_or_create_by(name: host['name']).tap do |r|
        r.url = host['url']
        r.kind = host['kind']
        r.icon_url = host['icon_url']
        r.status = host['status']
        r.online = host['online']
        r.status_checked_at = host['status_checked_at'] ? Time.parse(host['status_checked_at']) : nil
        r.response_time = host['response_time']
        r.last_error = host['last_error']
        r.can_crawl_api = host['can_crawl_api']
        r.host_url = host['host_url']
        r.repositories_url = host['repositories_url']
        r.owners_url = host['owners_url']
        r.last_synced_at = Time.now
        r.save
      end
    end
  end
end
