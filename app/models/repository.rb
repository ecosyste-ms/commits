require 'base64'

class Repository < ApplicationRecord
  class CloneError < StandardError; end
  class TransientCloneError < CloneError; end
  class TimeoutError < StandardError; end
  class SyncError < StandardError; end

  def self.sortable_columns
    {
      'last_synced_at' => 'last_synced_at',
      'total_commits' => 'total_commits',
      'total_committers' => 'total_committers',
      'created_at' => 'created_at',
      'updated_at' => 'updated_at',
      'stargazers_count' => 'stargazers_count',
      'full_name' => 'full_name',
    }
  end
  
  # Time when multi-line commit message fix was deployed
  MULTILINE_FIX_TIME = Time.parse('2025-09-05T21:42:32+01:00').freeze
  CLONE_TIMEOUT = 60
  
  belongs_to :host

  has_many :commits, dependent: :delete_all
  has_many :contributions, dependent: :delete_all
  has_many :committer_list, through: :contributions, source: :committer
  # has_many :committers, through: :contributions

  VALID_FULL_NAME = %r{\A[^\s,%:/]+(?:/[^\s,%:/]+)+\z}

  validates :full_name, presence: true
  validates :full_name, format: { with: VALID_FULL_NAME }, on: :create

  scope :active, -> { where(status: nil) }
  scope :crawlable, -> { where.not(host_id: Host.where(can_crawl_api: false).select(:id)) }
  scope :visible, -> { active.where.not(last_synced_at: nil).where.not(total_commits: nil) }
  scope :owner_visible, -> {
    where('NOT EXISTS (SELECT 1 FROM owners WHERE owners.host_id = repositories.host_id AND lower(owners.login) = repositories.owner AND owners.hidden = TRUE)')
  }
  scope :created_after, ->(date) { where('created_at > ?', date) }
  scope :updated_after, ->(date) { where('updated_at > ?', date) }
  scope :owner, ->(owner) { where(owner: owner.downcase) }

  scope :committer, ->(login) { 
    where("EXISTS (
      SELECT 1 FROM json_array_elements(committers::json) AS j
      WHERE j->>'login' = ?
    )", login)
  }

  scope :committer_emails, ->(emails) {
    listed = "EXISTS (SELECT 1 FROM json_array_elements(%s::json) AS j WHERE lower(j->>'email') IN (:emails))"
    where("#{listed % 'committers'} OR #{listed % 'past_year_committers'}", emails: emails.map(&:downcase))
  }
  scope :committer_email, ->(email) {
    where("EXISTS (
      SELECT 1 FROM json_array_elements(committers::json) AS j
      WHERE j->>'email' = ?
    )", email)
  }

  scope :committer_login_or_email, ->(login,email) {
    where("EXISTS (
      SELECT 1 FROM json_array_elements(committers::json) AS j
      WHERE j->>'login' = ? OR j->>'email' = ?
    )", login, email)
  }

  before_save :set_owner

  def self.sync_least_recently_synced
    Repository.visible.crawlable.preload(:host).order('last_synced_at ASC').limit(100).each(&:sync_async)
  end

  def self.sync_invisible
    Repository.active.crawlable.preload(:host).where(total_commits: nil).order('last_synced_at ASC NULLS FIRST').limit(100).each(&:sync_async)
  end

  def self.find_or_create_from_host(host, full_name)
    return nil unless full_name.present? && full_name.match?(VALID_FULL_NAME)
    host.repositories.find_by('lower(full_name) = ?', full_name.downcase) ||
      host.repositories.create!(full_name: full_name)
  end

  def self.find_or_create_from_url(url)
    # Parse URL to extract host and repo name
    if url =~ /https?:\/\/([^\/]+)\/(.+)/
      host_name = $1
      full_name = $2.sub(/\.git$/, '') # Remove .git suffix if present
      
      host = Host.find_by(name: host_name)
      return nil unless host
      
      repo = host.repositories.find_by('lower(full_name) = ?', full_name.downcase)
      return repo if repo
    end
    
    # If not found locally, try external API
    conn = Faraday.new('https://repos.ecosyste.ms') do |f|
      f.request :json
      f.request :retry
      f.response :json
      f.headers['User-Agent'] = 'commits.ecosyste.ms'
      f.headers['X-API-Key'] = ENV['ECOSYSTEMS_API_KEY'] if ENV['ECOSYSTEMS_API_KEY']
    end
    
    response = conn.get("api/v1/repositories/lookup?url=#{CGI.escape(url)}")
    return nil unless response.success?
    
    json = response.body
    host = Host.find_by(name: json['host']['name'])
    return nil unless host
    
    host.repositories.find_or_create_by(full_name: json['full_name'])
  end

  def to_s
    full_name
  end

  def to_param
    full_name
  end

  def subgroups
    return [] if full_name.split('/').size < 3
    full_name.split('/')[1..-2]
  end

  def project_slug
    full_name.split('/').last
  end

  def project_name
    full_name.split('/')[1..-1].join('/')
  end

  def set_owner
    self.owner = full_name.split('/').first&.downcase
  end

  def owner
    read_attribute(:owner) || full_name.split('/').first
  end

  def owner_hidden?
    host.owner_hidden?(owner)
  end

  def hidden_committer_emails
    @hidden_committer_emails ||= hidden_committer_rows.flat_map(&:first).compact.map(&:downcase).to_set
  end

  def hidden_committer_rows
    @hidden_committer_rows ||= host.committers.where(hidden: true).pluck(:emails, :updated_at)
  end

  def redact_committers(list)
    return list if hidden_committer_emails.empty?
    list.reject { |c| hidden_committer_emails.include?((c[:email] || c['email']).to_s.downcase) }
  end

  def redact_commits(list)
    return list if hidden_committer_emails.empty?
    list.each do |c|
      c[:author] = Commit::REDACTED_IDENTITY if hidden_author?(c[:author])
      c[:committer] = Commit::REDACTED_IDENTITY if hidden_author?(c[:committer])
    end
    list
  end

  # Stored rows can still name a committer hidden after they were written, so reads mask them too.
  def commits_for_display(records)
    redact_commits(records.to_a)
  end

  def commits_etag(records)
    [records, hidden_committer_emails.sort]
  end

  # Hiding a committer changes what a page shows without touching its commit rows.
  # A date has one-second precision, too coarse to show that a committer was hidden just after
  # a page was last served, so pages on a host with hidden committers are validated by ETag alone.
  def commits_last_modified(records)
    records.map(&:updated_at).compact.max if hidden_committer_rows.empty?
  end

  # Ordering by the stored identity would place a masked row by the name it hides.
  def commits_sort_for_display(sort)
    return sort unless %w[author committer].include?(sort.to_s) && hidden_committer_emails.any?
    Arel.sql(Commit.masked_identity_sql(sort.to_s, hidden_committer_emails))
  end

  def hidden_author?(str)
    return false if str.blank?
    email = str[/<([^>]+)>/, 1]
    email && hidden_committer_emails.include?(email.downcase)
  end

  def sync_async(remote_ip = '0.0.0.0')
    return if host.can_crawl_api == false

    SyncRepositoryWorker.perform_async(id)
  end

  def sync_pending?
    status.nil? && total_commits.nil?
  end

  def sync_details
    conn = Faraday.new(repos_api_url) do |f|
      f.request :json
      f.request :retry
      f.response :json
      f.headers['User-Agent'] = 'commits.ecosyste.ms'
    end
    response = conn.get
    if response.status == 404
      self.status = 'not_found'
      self.save
      return
    end
    return if response.status != 200
    json = response.body
    return unless json.is_a?(Hash)
    remote_host = json['host']
    if remote_host.is_a?(Hash) && remote_host['can_crawl_api'] == false
      host.update!(can_crawl_api: false) if host.name.casecmp?(remote_host['name'].to_s)
      return :crawl_disabled
    end

    self.status = json['status']
    self.default_branch = json['default_branch']
    self.description = json['description']
    self.stargazers_count = json['stargazers_count']
    self.fork = json['fork']
    self.archived = json['archived']
    self.icon_url = json['icon_url']
    self.size = json['size']
    self.save    
  end

  def repos_url
    "https://repos.ecosyste.ms/hosts/#{host.name}/repositories/#{full_name}"
  end

  def repos_api_url
    "https://repos.ecosyste.ms/api/v1/repositories/lookup?url=#{CGI.escape(html_url)}"
  end

  def folder_name
    full_name.split('/').last
  end

  def html_url
    "#{host.url}/#{full_name}"
  end

  def git_clone_url
    "#{host.url}/#{full_name}.git"
  end

  def git_env_no_prompt
    env = {
      'GIT_TERMINAL_PROMPT' => '0',
      'GIT_ASKPASS' => 'echo',
      'SSH_ASKPASS' => 'echo'
    }

    token = ENV['GITHUB_GIT_TOKEN']
    return env if token.blank?

    credentials = Base64.strict_encode64("x-access-token:#{token}")
    env.merge(
      'GIT_CONFIG_COUNT' => '1',
      'GIT_CONFIG_KEY_0' => 'http.https://github.com/.extraHeader',
      'GIT_CONFIG_VALUE_0' => "Authorization: Basic #{credentials}"
    )
  end

  def git_command(*args, timeout: nil)
    require 'open3'
    return Open3.capture3(git_env_no_prompt, 'git', *args) unless timeout

    # Its own process group, so a timeout also kills the helpers git spawns.
    Open3.popen3(git_env_no_prompt, 'git', *args, pgroup: true) do |stdin, stdout, stderr, wait_thread|
      stdin.close
      readers = [stdout, stderr].map do |io|
        Thread.new { io.read }.tap { |thread| thread.report_on_exception = false }
      end
      # A helper can hold the pipes open after git exits, so the readers share git's deadline.
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      finished = [wait_thread, *readers].all? do |thread|
        thread.join([deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max)
      end
      unless finished
        begin
          Process.kill('KILL', -wait_thread.pid)
        rescue Errno::ESRCH
          nil
        end
        raise TimeoutError, "git #{args.first} timed out after #{timeout} seconds"
      end
      [*readers.map(&:value), wait_thread.value]
    end
  end

  def default_branch
    # Use stored default_branch if available, fallback to HEAD
    super.present? ? super : 'HEAD'
  end

  def fetch_head_sha
    output, _, status = git_command('ls-remote', git_clone_url, 'HEAD')
    raise TransientCloneError, "Failed to look up HEAD for #{full_name}" unless status.success?

    output.each_line do |line|
      sha, ref = line.split
      return sha if ref == 'HEAD'
    end
    nil
  end

  def git_dir_args(dir)
    # Validate directory path to prevent directory traversal
    raise ArgumentError, "Invalid directory path" unless dir && File.directory?(dir)
    
    # Check if it's a bare repository (bare repos have HEAD file directly in the dir)
    # Non-bare repos have .git directory
    if File.exist?(File.join(dir, "HEAD"))
      ["--git-dir", dir]  # Separate arguments are safer than interpolation
    else
      ["-C", dir]
    end
  end
  
  def git_dir_arg(dir)
    # For backward compatibility with string interpolation
    git_dir_args(dir).join(" ")
  end
  
  def clone_repository(dir)
    # Clone into a subdirectory to keep the structure clean
    repo_path = File.join(dir, "repo")
    # --filter=blob:none + --no-checkout: we only read commit metadata (log/shortlog),
    # so skip blob fetch and working-tree write entirely
    output, error, status = git_command('clone', '--filter=blob:none', '--no-checkout', '--single-branch', '--quiet', git_clone_url, repo_path, timeout: CLONE_TIMEOUT)

    unless status.success?
      full_output = [output, error].compact.join("\n")
      # Check if the repository has been deleted from GitHub or is private
      if full_output.include?("could not read Username") ||
         full_output.include?("Repository not found") ||
         full_output.include?("Authentication failed") ||
         full_output.include?("terminal prompts disabled") ||
         full_output.include?("Permission denied") ||
         full_output.include?("remote: Not Found") ||
         full_output.match?(/repository '.*' not found/)
        update_column(:status, 'not_found')
        raise CloneError, "Repository #{full_name} appears to be deleted or private"
      end
      raise TransientCloneError, "Failed to clone #{full_name}: #{full_output}"
    end
  end

  # TODO support hg and svn repos

  def full_name_valid?
    full_name.present? && full_name.match?(VALID_FULL_NAME)
  end

  def should_skip_sync?
    unless full_name_valid?
      update_columns(status: 'invalid', last_synced_at: Time.now)
      return true
    end
    return true if sync_details == :crawl_disabled
    if status == 'not_found'
      # Update last_synced_at even for not_found repos to avoid repeated attempts
      update_column(:last_synced_at, Time.now)
      return true
    end
    false
  end

  def sync_all(force: false, pushed: false)
    return if host.can_crawl_api == false
    return if owner_hidden?
    if should_skip_sync?
      Rails.logger.info "Skipping sync for #{full_name} - should_skip_sync returned true"
      return
    end

    if pushed
      head = fetch_head_sha
      return if head.blank?
      # last_synced_commit is saved before commits are stored, so it cannot show that they were.
      return if head == last_synced_commit && commits_scan_sha.blank? && (stored_commits_sha == head || !store_commits?)
    end

    # Automatically force sync if repository was last synced before multi-line commit message fix
    if last_synced_at.present? && last_synced_at < MULTILINE_FIX_TIME
      Rails.logger.info "Forcing full sync for #{full_name} due to multi-line commit message fix"
      force = true
    end
    
    # If forcing, clear existing data
    if force
      transaction do
        commits.delete_all
        update_columns(last_synced_commit: nil, stored_commits_sha: nil, commits_scan_sha: nil, commits_scan_offset: nil, total_commits: 0)
      end
    end
    
    begin
      Dir.mktmpdir do |dir|
        # Clone repository once
        begin
          clone_repository(dir)
        rescue TimeoutError
          raise TimeoutError, "Clone timed out for #{full_name} after #{CLONE_TIMEOUT} seconds"
        end
        
        repo_dir = File.join(dir, "repo")
        
        # Count commits and update statistics
        counts = count_commits_internal(repo_dir)
        update(counts)
        
        # Sync commits
        sync_commits_batch(repo_dir, force: force)
        
        # Handle committers
        if committers.present?
          fetch_all_logins
          create_committer_join_records
        end
      end
      update!(status: nil)
    rescue TransientCloneError
      raise
    rescue => e
      self.status = 'too_large' if e.message.include?('timed out') || e.message.include?('too many committers')
      self.save
      puts "Error syncing repository #{full_name}: #{e}"
    ensure
      # Always update last_synced_at, even if sync failed or repo is too_large
      update_column(:last_synced_at, Time.now) unless destroyed?
    end
  end


  def count_commits_internal(dir)
    # First check if this is a git repository
    last_commit, _error, head_status = git_command(*git_dir_args(dir), 'rev-parse', 'HEAD')
    if last_commit.strip.empty? || !head_status.success?
      _output, _error, repository_status = git_command(*git_dir_args(dir), 'rev-parse', '--git-dir')
      return {} unless repository_status.success?

      return empty_commit_counts
    end
    last_commit = last_commit.strip
    
    output = `git #{git_dir_arg(dir)} shortlog -s -n -e --no-merges HEAD 2>/dev/null`
    # Force UTF-8 encoding and replace invalid characters
    output = output.force_encoding('UTF-8')
    unless output.valid_encoding?
      output = output.encode('UTF-8', invalid: :replace, undef: :replace, replace: '?')
    end

    past_year_output = `git #{git_dir_arg(dir)} shortlog -s -n -e --no-merges --since="1 year ago" HEAD 2>/dev/null`
    # Force UTF-8 encoding and replace invalid characters
    past_year_output = past_year_output.force_encoding('UTF-8')
    unless past_year_output.valid_encoding?
      past_year_output = past_year_output.encode('UTF-8', invalid: :replace, undef: :replace, replace: '?')
    end

    committers = redact_committers(parse_commit_counts(output))

    return {} if committers.size > 10000

    past_year_committers = redact_committers(parse_commit_counts(past_year_output))

    total_commits = committers.sum{|h| h[:count]}
    total_bot_commits = committers.select{|h| h[:name].ends_with?('[bot]')}.sum{|h| h[:count]}

    past_year_total_commits = past_year_committers.sum{|h| h[:count]}
    past_year_total_bot_commits = past_year_committers.select{|h| h[:name].ends_with?('[bot]')}.sum{|h| h[:count]}

    if past_year_committers.first
      past_year_dds = 1 - (past_year_committers.first[:count].to_f / past_year_total_commits)
      past_year_mean_commits = (past_year_total_commits.to_f / past_year_committers.length)
    else
      past_year_dds = 0
      past_year_mean_commits = 0
    end

    updates = {
      committers: committers,
      last_synced_commit: last_commit,
      total_commits: total_commits,
      total_committers: committers.length,
      total_bot_commits: total_bot_commits,
      total_bot_committers: committers.select{|h| h[:name].ends_with?('[bot]')}.length,
      mean_commits: committers.any? ? (total_commits.to_f / committers.length) : 0,
      dds: committers.any? ? 1 - (committers.first[:count].to_f / total_commits) : 0,
      past_year_committers: past_year_committers,
      past_year_total_commits: past_year_total_commits,
      past_year_total_committers: past_year_committers.length,
      past_year_total_bot_commits: past_year_total_bot_commits,
      past_year_total_bot_committers: past_year_committers.select{|h| h[:name].ends_with?('[bot]')}.length,
      past_year_mean_commits: past_year_mean_commits,
      past_year_dds: past_year_dds,
      last_synced_at: Time.now
    }
  end

  def empty_commit_counts
    {
      committers: [],
      last_synced_commit: nil,
      total_commits: 0,
      total_committers: 0,
      total_bot_commits: 0,
      total_bot_committers: 0,
      mean_commits: 0,
      dds: 0,
      past_year_committers: [],
      past_year_total_commits: 0,
      past_year_total_committers: 0,
      past_year_total_bot_commits: 0,
      past_year_total_bot_committers: 0,
      past_year_mean_commits: 0,
      past_year_dds: 0,
      last_synced_at: Time.current
    }
  end

  def parse_commit_counts(output)
    # parse the output of the git command
    # return an array of hashes with the author and commit count
    lines = output.split("\n").map do |line|
      count, author = line.split("\t")
      name, email = author.split("<")
      email.gsub!(/[<>]/, '')
      # Remove null characters from name and email
      name = name.strip.gsub("\u0000", '') if name
      email = email.gsub("\u0000", '') if email
      # TEMPORARILY DISABLED - fetch_existing_login is slow
      # login = fetch_existing_login(email)
      login = nil
      { name: name, email: email, login: login, count: count.to_i }
    end

    c = lines.group_by{|h| h[:email]}.map do |email, lines|
      { name: lines.first[:name], email: email, login: lines.first[:login], count: lines.sum{|h| h[:count]} }
    end.sort_by{|h| h[:count]}.reverse

    c_with_login = c.select{|h| h[:login].present? }
    c_without_login = c.select{|h| h[:login].blank? }
    grouped_logins = c_with_login.group_by{|h| h[:login]}.map do |login, lines|
      { name: lines.first[:name], email: lines.first[:email], login: login, count: lines.sum{|h| h[:count]} }
    end
    (grouped_logins + c_without_login).sort_by{|h| h[:count]}.reverse
  end

  def group_commits_by_login
    return unless committers
    updated_committers_with_login = committers.select{|h| h['login'].present? }.group_by{|h| h["login"]}.map do |login, lines|
      { 'name' => lines.first["name"], 'email' => lines.first['email'], 'login' => login, 'count' => lines.sum{|h| h["count"]} }
    end

    updated_committers = (committers.select{|h| h['login'].blank? } + updated_committers_with_login).sort_by{|h| h['count']}.reverse

    updates = {
      committers: updated_committers,
      total_committers: updated_committers.length,
      total_bot_committers: updated_committers.select{|h| h['name'].ends_with?('[bot]')}.length,
      total_bot_commits: updated_committers.select{|h| h['name'].ends_with?('[bot]')}.sum{|h| h['count']},
      mean_commits: (total_commits.to_f / updated_committers.length),
      dds: 1 - (updated_committers.first['count'].to_f / total_commits),
    }

    if past_year_committers && past_year_committers.length > 0
      updated_past_year_committers_with_login = past_year_committers.select{|h| h['login'].present? }.group_by{|h| h["login"]}.map do |login, lines|
        { 'name' => lines.first["name"], 'email' => lines.first['email'], 'login' => login, 'count' => lines.sum{|h| h["count"]} }
      end
  
      updated_past_year_committers = (past_year_committers.select{|h| h['login'].blank? } + updated_past_year_committers_with_login).sort_by{|h| h['count']}.reverse

      updates[:past_year_committers] = updated_past_year_committers
      updates[:past_year_total_committers] = updated_past_year_committers.length
      updates[:past_year_total_bot_committers] = updated_past_year_committers.select{|h| h['name'].ends_with?('[bot]')}.length
      updates[:past_year_total_bot_commits] = updated_past_year_committers.select{|h| h['name'].ends_with?('[bot]')}.sum{|h| h['count']}
      updates[:past_year_mean_commits] = (past_year_total_commits.to_f / updated_past_year_committers.length)
      updates[:past_year_dds] = 1 - (updated_past_year_committers.first['count'].to_f / past_year_total_commits)
    end

    update(updates)
  end

  def fetch_login(email)
    return nil if host.name != 'GitHub'

    return if REDIS.sismember('github_emails_nil', email)

    if email.include?('@users.noreply.github.com')
      login = email.gsub!('@users.noreply.github.com', '').split('+').last
      return login
    end

    existing_login = Committer.email(email).to_a.first.try(:login)
    return existing_login if existing_login
    # TODO should be host agnostic
    commit = api_client.list_commits(full_name, author: email, per_page: 1).first
    return nil if commit.nil?
    login = commit.author.try(:login)
    REDIS.sadd('github_emails_nil', email) if login.nil?
    return nil if login.nil?
    # find committer by login and add email to committer
    committer = host.committers.create_or_find_by(login: login)
    committer.emails = (committer.emails.to_a + [email]).uniq
    committer.save
    committer.login
  rescue => e
    puts e
    nil
  end

  def fetch_all_logins
    return nil if host.name != 'GitHub'
    return if status == 'not_found'
    return if committers.nil?

    committers.each do |committer|
      next if committer['login'].present?
      committer['login'] = fetch_login(committer['email'])
    end

    if past_year_committers
      past_year_committers.each do |committer|
        next if committer['login'].present?
        committer['login'] = fetch_login(committer['email'])
      end
    end

    update(committers: committers, past_year_committers: past_year_committers)

    group_commits_by_login
  end

  def fetch_existing_login(email)
    return nil if host.name != 'GitHub'

    return nil if REDIS.sismember('github_emails_nil', email)

    if email.include?('@users.noreply.github.com')
      login = email.gsub!('@users.noreply.github.com', '').split('+').last
      return login
    end

    existing_login = host.committers.email(email).to_a.first.try(:login)
    return existing_login if existing_login
    nil
  end

  def fetch_all_existing_logins
    return nil if host.name != 'GitHub'
    return if committers.nil?

    committers.each do |committer|
      next if committer['login'].present?
      committer['login'] = fetch_existing_login(committer['email'])
    end

    if past_year_committers
      past_year_committers.each do |committer|
        next if committer['login'].present?
        committer['login'] = fetch_existing_login(committer['email'])
      end
    end

    update(committers: committers, past_year_committers: past_year_committers)

    group_commits_by_login
  end

  def committer_url(login)
    "#{host.url}/#{login}"
  end

  def token_set_key
    "github_tokens"
  end

  def list_tokens
    REDIS.smembers(token_set_key)
  end

  def fetch_random_token
    REDIS.srandmember(token_set_key)
  end

  def add_tokens(tokens)
    REDIS.sadd(token_set_key, tokens)
  end

  def remove_token(token)
    REDIS.srem(token_set_key, token)
  end

  def check_tokens
    list_tokens.each do |token|
      begin
        api_client(token).rate_limit!
      rescue Octokit::Unauthorized, Octokit::AccountSuspended
        puts "Removing token #{token}"
        remove_token(token)
      end
    end
  end

  def commits_count
    commits.count
  end

  # forks repeat their parent's history and huge single-author repos are generated data;
  # totals are still counted from the clone
  def store_commits?
    return false if fork?
    !(total_commits.to_i > 50_000 && total_committers.to_i <= 10 && dds && dds < 0.1)
  end

  def sync_commits_batch(repo_dir, force: false)
    start_time = Time.now
    total_processed = 0

    begin
      head_sha, _error, head_status = git_command(*git_dir_args(repo_dir), 'rev-parse', 'HEAD')
      head_sha = head_status.success? ? head_sha.strip.presence : nil
      return 0 unless head_sha

      update_columns(stored_commits_sha: nil, commits_scan_sha: nil, commits_scan_offset: nil) if force
      out_of_time = false

      until !store_commits? || stored_commits_sha == head_sha || out_of_time
        # An unfinished read carries on towards the HEAD it started from: commits added since
        # would shift every offset counted from the new HEAD.
        resuming = commits_scan_sha.present? && commit_ancestor?(repo_dir, commits_scan_sha)
        target = resuming ? commits_scan_sha : head_sha
        offset = resuming ? commits_scan_offset.to_i : 0
        # Everything up to stored_commits_sha is already stored, unless history was rewritten since.
        # Checked against the target so a resumed read keeps the range its offset was counted in.
        since = stored_commits_sha && commit_ancestor?(repo_dir, stored_commits_sha, target) ? stored_commits_sha : nil
        commits_to_read = count_commits_in_repo(repo_dir, since, target)
        batch_size = commit_batch_size(commits_to_read)

        while offset < commits_to_read && !out_of_time
          hidden_before = hidden_committer_emails
          batch = fetch_commits_paginated(repo_dir, offset, batch_size, since, target)

          cleaned_batch = batch.map do |commit|
            commit.transform_values do |value|
              value.is_a?(String) ? value.gsub("\u0000", '') : value
            end
          end

          # Deduplicate by SHA to prevent PG::CardinalityViolation
          cleaned_batch = cleaned_batch.uniq { |c| c[:sha] }

          # A stored commit never changes, so rows that already exist are skipped rather than rewritten.
          cleaned_batch.each_slice(1000) do |chunk|
            Commit.insert_all(chunk, unique_by: [:repository_id, :sha], returning: false)
          end

          # A committer hidden while this page was being read and written was not redacted in it.
          @hidden_committer_emails = @hidden_committer_rows = nil
          hidden_since = hidden_committer_emails - hidden_before
          commits.where(sha: cleaned_batch.map { |c| c[:sha] }).redact_identities(hidden_since) if hidden_since.any?

          total_processed += cleaned_batch.size
          offset += batch_size
          out_of_time = (Time.now - start_time) >= sync_time_limit
        end

        if offset >= commits_to_read
          # Commits added after a resumed read began are still unread, and stay marked as such.
          unread = target == head_sha ? nil : head_sha
          update_columns(stored_commits_sha: target, commits_scan_sha: unread, commits_scan_offset: unread && 0)
        else
          update_columns(commits_scan_sha: target, commits_scan_offset: offset)
        end
      end

      synced = { last_synced_commit: head_sha, last_synced_at: Time.current }
      # Nothing is left to read, so a marker from an abandoned read would only cause more clones.
      synced.merge!(commits_scan_sha: nil, commits_scan_offset: nil) if !store_commits? || stored_commits_sha == head_sha
      update_columns(synced)

      total_processed
    rescue => e
      Rails.logger.error "Error syncing commits for #{full_name}: #{e.message}"
      raise SyncError, "Failed to sync commits for #{full_name}: #{e.message}"
    end
  end

  def commit_ancestor?(dir, sha, descendant = 'HEAD')
    return false unless sha.match?(/\A\h{40,64}\z/)
    _output, _error, status = git_command(*git_dir_args(dir), 'merge-base', '--is-ancestor', sha, descendant)
    status.success?
  end

  def sync_time_limit
    300
  end

  def commit_batch_size(commits_to_read)
    if commits_to_read > 100000
      10000
    elsif commits_to_read > 50000
      5000
    elsif commits_to_read > 10000
      2000
    else
      1000
    end
  end

  def count_commits_in_repo(dir, since = nil, upto = 'HEAD')
    output, error, status = git_command(*git_dir_args(dir), 'rev-list', '--count', since ? "#{since}..#{upto}" : upto)
    raise SyncError, "git rev-list failed for #{full_name}: #{error}" unless status.success?
    output.strip.to_i
  end
  
  def fetch_commits_paginated(dir, offset, limit, after_sha = nil, upto = 'HEAD')
    format = "%H%x00%P%x00%an%x00%ae%x00%cn%x00%ce%x00%aI%x00%B"
    
    # Build command with pagination
    git_cmd = ["git"] + git_dir_args(dir) + [
      "log",
      "--format=#{format}",
      "-z",  # NUL-delimited output
      "--skip=#{offset}",
      "-n", limit.to_s,
      after_sha ? "#{after_sha}..#{upto}" : upto
    ]
    
    require 'open3'
    output, stderr, status = Open3.capture3(*git_cmd)
    
    unless status.exitstatus == 0
      raise SyncError, "git log failed for #{full_name}: exit #{status.exitstatus}, stderr: #{stderr}"
    end
    
    # Parse the output
    commits = parse_commit_output(output)
    
    commits
  end

  def parse_commit_output(output)
    output = output.force_encoding('UTF-8')
    unless output.valid_encoding?
      output = output.encode('UTF-8', invalid: :replace, undef: :replace, replace: '?')
    end
    
    commits = []
    repo_id = id
    
    # With -z flag and NUL format, parse carefully
    # The limit keeps the empty last field of a commit whose message is empty.
    fields = output.chomp("\0").split("\0", -1)
    
    i = 0
    while i < fields.length
      # Need at least 8 fields for a complete commit
      break if i + 7 >= fields.length
      
      sha = fields[i]
      parents = fields[i + 1]
      author_name = fields[i + 2]
      author_email = fields[i + 3]
      committer_name = fields[i + 4]
      committer_email = fields[i + 5]
      timestamp = fields[i + 6]
      message = fields[i + 7]
      
      # Move to next set of fields
      i += 8
      
      additions = 0
      deletions = 0  
      files = 0
      
      # Check if there's numstat data (it would be in the next field)
      # Numstat format is like: "1\t2\tfile.txt\n3\t4\tother.txt"
      if i < fields.length && !fields[i].empty?
        numstat = fields[i]
        if numstat.match(/^\d+\t\d+\t/)
          numstat.each_line do |line|
            if match = line.match(/^(\d+|-)\t(\d+|-)\t/)
              add = match[1] == '-' ? 0 : match[1].to_i
              del = match[2] == '-' ? 0 : match[2].to_i
              additions += add
              deletions += del
              files += 1
            end
          end
          i += 1 # Skip the numstat field
        end
      end
      
      cleaned_message = message.strip
      
      commits << {
        repository_id: repo_id,
        sha: sha,
        message: cleaned_message,
        timestamp: timestamp,
        merge: parents.include?(' '),
        author: "#{author_name} <#{author_email}>",
        committer: "#{committer_name} <#{committer_email}>",
        stats: [files, additions, deletions],
        co_author_email: Commit.extract_co_author_from_message(cleaned_message)
      }
    end

    redact_commits(commits)
  end

  def committer_records
    return [] if committers.nil?
    grouped_committers = committers.map do |committer|
      next unless committer['login'].present? || committer['email'].present?
    
      c = host.committers.find_by(login: committer['login']) if committer['login'].present?
      c ||= host.committers.email(committer['email']).to_a.first
    
      next unless c
    
      { committer_id: c.id, commit_count: committer['count'] }
    end.compact
    
    grouped_committers = grouped_committers.group_by { |c| c[:committer_id] }.map do |committer_id, records|
      {
        committer_id: committer_id,
        commit_count: records.sum { |r| r[:commit_count].to_i }
      }
    end
  end

  def create_committer_join_records
    committer_records.each do |record|
      Contribution.find_or_create_by(repository_id: id, committer_id: record[:committer_id]) do |contribution|
        contribution.commit_count = record[:commit_count]
      end
    end
  end

  private

  def api_client(token = nil, options = {})
    token = fetch_random_token if token.nil?
    Octokit::Client.new({access_token: token}.merge(options))
  end
end
