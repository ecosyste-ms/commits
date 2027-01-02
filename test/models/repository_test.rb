require "test_helper"
require "tmpdir"

class RepositoryTest < ActiveSupport::TestCase
  context 'associations' do
    should belong_to(:host)
    should have_many(:commits)
  end

  context 'validations' do
    should validate_presence_of(:full_name)
    should allow_value('owner/repo').for(:full_name)
    should allow_value('group/sub/project').for(:full_name)
    should_not allow_value('bareowner').for(:full_name).on(:create)
    should_not allow_value('tj%2Fasset').for(:full_name).on(:create)
    should_not allow_value('a/b, https://github.com/c/d').for(:full_name).on(:create)
    should_not allow_value('https://github.com/a/b').for(:full_name).on(:create)
  end

  context '.sync_least_recently_synced' do
    should 'enqueue visible repos ordered by oldest last_synced_at' do
      host = create(:host)
      old = create(:repository, :with_commits, host: host, last_synced_at: 2.days.ago)
      new = create(:repository, :with_commits, host: host, last_synced_at: 1.hour.ago)
      invisible = create(:repository, host: host, last_synced_at: 3.days.ago, total_commits: nil)

      SyncRepositoryWorker.clear
      Repository.sync_least_recently_synced

      enqueued = SyncRepositoryWorker.jobs.map { |j| j['args'].first }
      assert_equal [old.id, new.id], enqueued
      refute_includes enqueued, invisible.id
    end
  end

  context '.sync_invisible' do
    should 'enqueue active repos with nil total_commits, never-synced first' do
      host = create(:host)
      never_synced = create(:repository, :not_synced, host: host)
      synced_no_commits = create(:repository, host: host, last_synced_at: 1.day.ago, total_commits: nil)
      visible = create(:repository, :with_commits, host: host)
      inactive = create(:repository, host: host, status: 'not_found', total_commits: nil)

      SyncRepositoryWorker.clear
      Repository.sync_invisible

      enqueued = SyncRepositoryWorker.jobs.map { |j| j['args'].first }
      assert_includes enqueued, never_synced.id
      assert_includes enqueued, synced_no_commits.id
      assert enqueued.index(never_synced.id) < enqueued.index(synced_no_commits.id)
      refute_includes enqueued, visible.id
      refute_includes enqueued, inactive.id
    end
  end

  test 'disabled hosts cannot fill either scheduler before the limit is applied' do
    disabled = create(:host, can_crawl_api: false)
    create_list(:repository, 100, host: disabled, total_commits: 1, last_synced_at: 3.days.ago)
    create_list(:repository, 100, :not_synced, host: disabled)
    enabled = create(:host)
    visible = create(:repository, host: enabled, total_commits: 1, last_synced_at: 1.day.ago)
    invisible = create(:repository, host: enabled, total_commits: nil, last_synced_at: 1.day.ago)

    SyncRepositoryWorker.clear
    Repository.sync_least_recently_synced
    assert_equal [[visible.id]], SyncRepositoryWorker.jobs.pluck('args')

    SyncRepositoryWorker.clear
    Repository.sync_invisible
    assert_includes SyncRepositoryWorker.jobs.pluck('args'), [invisible.id]
  end

  test 'a host with an unknown crawl policy can still enqueue a sync' do
    @host.update!(can_crawl_api: nil)
    SyncRepositoryWorker.clear
    Repository.sync_invisible
    assert_includes SyncRepositoryWorker.jobs.pluck('args'), [@repository.id]
  end

  def setup
    @host = Host.create!(name: "github.com", url: "https://github.com", kind: "github")
    @repository = Repository.create!(
      host: @host,
      full_name: "test/repo",
      owner: "test"
    )
  end

  test "sync_pending? is true before a repository produces a commit count" do
    assert_predicate @repository, :sync_pending?
  end

  test "sync_pending? is false for a synced repository with no commits" do
    @repository.update!(total_commits: 0)

    refute_predicate @repository, :sync_pending?
  end

  test "sync_pending? is false for a repository with a terminal status" do
    @repository.update!(status: 'not_found')

    refute_predicate @repository, :sync_pending?
  end

  # Class method tests
  test "find_or_create_from_host finds existing repository" do
    existing_repo = @host.repositories.create!(full_name: "existing/repo")
    
    found_repo = Repository.find_or_create_from_host(@host, "existing/repo")
    
    assert_equal existing_repo.id, found_repo.id
    assert_equal "existing/repo", found_repo.full_name
  end

  test "find_or_create_from_host creates new repository when not found" do
    assert_difference 'Repository.count', 1 do
      new_repo = Repository.find_or_create_from_host(@host, "new/repo")
      
      assert_equal "new/repo", new_repo.full_name
      assert_equal @host.id, new_repo.host_id
    end
  end

  test "find_or_create_from_host returns nil for malformed full_name" do
    assert_no_difference 'Repository.count' do
      assert_nil Repository.find_or_create_from_host(@host, "bareowner")
      assert_nil Repository.find_or_create_from_host(@host, "foo%2Fbar")
      assert_nil Repository.find_or_create_from_host(@host, "a/b, https://x/y")
    end
  end

  test "repository paths require a name between each pair of separators" do
    assert_no_difference 'Repository.count' do
      %w[/owner/repo owner//repo owner/repo/ group/subgroup//repo].each do |path|
        assert_nil Repository.find_or_create_from_host(@host, path), path
      end
    end
    nested = Repository.find_or_create_from_host(@host, 'group/subgroup/repo')
    assert_equal 'group/subgroup/repo', nested.full_name
  end

  test "find_or_create_from_host is case insensitive" do
    existing_repo = @host.repositories.create!(full_name: "CaseSensitive/Repo")
    
    found_repo = Repository.find_or_create_from_host(@host, "casesensitive/repo")
    
    assert_equal existing_repo.id, found_repo.id
  end

  test "find_or_create_from_url finds repository from URL" do
    existing_repo = @host.repositories.create!(full_name: "owner/repo")
    
    found_repo = Repository.find_or_create_from_url("https://github.com/owner/repo")
    
    assert_equal existing_repo.id, found_repo.id
  end

  test "find_or_create_from_url strips .git suffix" do
    existing_repo = @host.repositories.create!(full_name: "owner/repo")
    
    found_repo = Repository.find_or_create_from_url("https://github.com/owner/repo.git")
    
    assert_equal existing_repo.id, found_repo.id
  end

  test "find_or_create_from_url returns nil for unknown host" do
    repo = Repository.find_or_create_from_url("https://unknown-host.com/owner/repo")
    
    assert_nil repo
  end

  test "find_or_create_from_url falls back to external API" do
    stub_request(:get, "https://repos.ecosyste.ms/api/v1/repositories/lookup?url=https://github.com/new/repo")
      .to_return(status: 200, body: {
        host: { name: "github.com" },
        full_name: "new/repo"
      }.to_json, headers: {'Content-Type' => 'application/json'})
    
    assert_difference 'Repository.count', 1 do
      repo = Repository.find_or_create_from_url("https://github.com/new/repo")
      
      assert_equal "new/repo", repo.full_name
      assert_equal @host.id, repo.host_id
    end
  end

  test "git environment remains unauthenticated without a token" do
    ENV.stubs(:[]).with('GITHUB_GIT_TOKEN').returns(nil)

    env = @repository.git_env_no_prompt

    assert_equal '0', env['GIT_TERMINAL_PROMPT']
    refute env.key?('GIT_CONFIG_COUNT')
  end

  test "git environment authenticates GitHub requests with a scoped header" do
    ENV.stubs(:[]).with('GITHUB_GIT_TOKEN').returns('test-token')

    env = @repository.git_env_no_prompt

    credentials = Base64.strict_encode64('x-access-token:test-token')
    assert_equal '1', env['GIT_CONFIG_COUNT']
    assert_equal 'http.https://github.com/.extraHeader', env['GIT_CONFIG_KEY_0']
    assert_equal "Authorization: Basic #{credentials}", env['GIT_CONFIG_VALUE_0']
  end

  # Tests for deleted repository handling
  test "clone_repository marks repository as not_found when deleted from GitHub" do
    Dir.mktmpdir do |dir|
      # Stub the git clone command to simulate a deleted repository error
      @repository.stubs(:git_command).with('clone', '--filter=blob:none', '--no-checkout', '--single-branch', '--quiet', @repository.git_clone_url, anything, timeout: Repository::CLONE_TIMEOUT).returns(
        ["", "fatal: could not read Username for 'https://github.com': No such device or address", stub(success?: false)]
      )
      
      error = assert_raises(Repository::CloneError) do
        @repository.clone_repository(dir)
      end
      
      assert_match(/appears to be deleted or private/, error.message)
      assert_equal 'not_found', @repository.reload.status
    end
  end

  test "clone_repository marks repository as not_found when repository not found" do
    Dir.mktmpdir do |dir|
      # Stub the git clone command to simulate a repository not found error
      output = "ERROR: Repository not found."
      @repository.stubs(:`).returns(output)
      `exit 1` # Set $? to indicate failure
      
      error = assert_raises(Repository::CloneError) do
        @repository.clone_repository(dir)
      end
      
      assert_match(/appears to be deleted or private/, error.message)
      assert_equal 'not_found', @repository.reload.status
    end
  end

  test "clone_repository marks repository as not_found on remote: Not Found" do
    Dir.mktmpdir do |dir|
      @repository.stubs(:git_command).with('clone', '--filter=blob:none', '--no-checkout', '--single-branch', '--quiet', @repository.git_clone_url, anything, timeout: Repository::CLONE_TIMEOUT).returns(
        ["", "remote: Not Found\nfatal: repository 'https://github.com/test/repo.git/' not found", stub(success?: false)]
      )

      error = assert_raises(Repository::CloneError) do
        @repository.clone_repository(dir)
      end

      refute_kind_of Repository::TransientCloneError, error
      assert_match(/appears to be deleted or private/, error.message)
      assert_equal 'not_found', @repository.reload.status
    end
  end

  test "should_skip_sync? marks repository invalid when full_name is malformed" do
    @repository.update_column(:full_name, 'a/b, https://github.com/c/d')

    assert @repository.should_skip_sync?
    assert_equal 'invalid', @repository.reload.status
    assert_not_nil @repository.last_synced_at
  end

  test "clone_repository raises transient CloneError for other failures" do
    Dir.mktmpdir do |dir|
      # Stub the git clone command to simulate a different error
      @repository.stubs(:git_command).with('clone', '--filter=blob:none', '--no-checkout', '--single-branch', '--quiet', @repository.git_clone_url, anything, timeout: Repository::CLONE_TIMEOUT).returns(
        ["", "fatal: unable to access 'https://github.com/test/repo.git/': Connection timed out", stub(success?: false)]
      )
      
      error = assert_raises(Repository::TransientCloneError) do
        @repository.clone_repository(dir)
      end
      
      assert_match(/Connection timed out/, error.message)
      # Should not change status for other errors
      assert_not_equal 'not_found', @repository.reload.status
    end
  end

  # Co-author extraction tests
  test "parse_commit_output parses single line correctly" do
    # First test with a simple single-line message
    # SHA needs to be 40 hex characters
    sha = "a" * 40
    # Format: sha\0parents\0author_name\0author_email\0committer_name\0committer_email\0timestamp\0message
    output = "#{sha}\x00\x00John\x00john@example.com\x00John\x00john@example.com\x002024-01-01T10:00:00Z\x00Simple message"
    
    commits = @repository.parse_commit_output(output)
    
    assert_equal 1, commits.length, "Should parse one commit"
    commit = commits.first
    
    assert_equal sha, commit[:sha]
    assert_equal "Simple message", commit[:message]
  end
  
  test "parse_commit_output handles multi-line messages with NUL delimiter" do
    # Create test output with NUL delimiter (\x00) between fields
    # SHA needs to be 40 hex characters
    sha = "b" * 40
    message = "feat: add new feature\n\nThis is the body\nwith multiple lines"
    timestamp = "2024-01-01T10:00:00Z"
    author_name = "John Doe"
    author_email = "john@example.com"
    committer_name = "Jane Doe"
    committer_email = "jane@example.com"
    parents = ""
    
    # Build the output string with NUL delimiters
    # Format: sha\0parents\0author_name\0author_email\0committer_name\0committer_email\0timestamp\0message
    output = "#{sha}\x00#{parents}\x00#{author_name}\x00#{author_email}\x00#{committer_name}\x00#{committer_email}\x00#{timestamp}\x00#{message}"
    
    commits = @repository.parse_commit_output(output)
    
    assert_equal 1, commits.length
    commit = commits.first
    
    assert_equal sha, commit[:sha]
    assert_equal message.strip, commit[:message]
    assert_match(/feat: add new feature/, commit[:message])
    assert_match(/This is the body/, commit[:message])
    assert_match(/with multiple lines/, commit[:message])
  end

  test "parse_commit_output extracts co_author_email" do
    # Use NUL (\x00) as delimiter to match the new format
    # SHAs need to be 40 hex characters
    sha1 = "c" * 40
    sha2 = "d" * 40
    # Format: sha\0parents\0author_name\0author_email\0committer_name\0committer_email\0timestamp\0message
    output = "#{sha1}\x00 \x00John Doe\x00john@example.com\x00John Doe\x00john@example.com\x002024-01-01T10:00:00Z\x00Fix bug\n\nCo-authored-by: Claude <noreply@anthropic.com>\x00"
    output += "#{sha2}\x00 \x00Jane Doe\x00jane@example.com\x00Jane Doe\x00jane@example.com\x002024-01-02T10:00:00Z\x00Regular commit"
    
    commits = @repository.parse_commit_output(output)
    
    assert_equal 2, commits.length
    assert_equal "noreply@anthropic.com", commits[0][:co_author_email]
    assert_nil commits[1][:co_author_email]
  end

  test "parse_commit_output with single-line message and numstat" do
    # First test with single-line message to make sure basic parsing works
    sha1 = "a" * 40
    # Format: sha\0parents\0author_name\0author_email\0committer_name\0committer_email\0timestamp\0message\0numstat
    output = "#{sha1}\x00 \x00John Doe\x00john@example.com\x00John Doe\x00john@example.com\x002024-01-01T10:00:00Z\x00Simple commit\x001\t2\tfile.txt\0"
    
    commits = @repository.parse_commit_output(output)
    
    assert_equal 1, commits.length
    commit = commits.first
    assert_equal sha1, commit[:sha]
    assert_equal "Simple commit", commit[:message]
    assert_equal [1, 1, 2], commit[:stats] # files, additions, deletions
  end

  test "parse_commit_output extracts co_author_email with numstat" do
    # Using null-separated format like actual git log output with NUL delimiter
    sha1 = "e" * 40
    sha2 = "f" * 40
    # Format: sha\0parents\0author_name\0author_email\0committer_name\0committer_email\0timestamp\0message\0numstat\0
    output = "#{sha1}\x00 \x00John Doe\x00john@example.com\x00John Doe\x00john@example.com\x002024-01-01T10:00:00Z\x00Fix bug\n\nCo-authored-by: User <user@example.com>\x001\t2\tfile.txt\x00"
    output += "#{sha2}\x00 \x00Jane Doe\x00jane@example.com\x00Jane Doe\x00jane@example.com\x002024-01-02T10:00:00Z\x00Normal commit\x003\t4\tother.txt\0"
    
    commits = @repository.parse_commit_output(output)
    
    assert_equal 2, commits.length
    assert_equal "user@example.com", commits[0][:co_author_email]
    assert_nil commits[1][:co_author_email]
    # Check stats were parsed correctly  
    assert_equal [1, 1, 2], commits[0][:stats] # files, additions, deletions
    assert_equal [1, 3, 4], commits[1][:stats]
  end

  test "sync_details fetches repo metadata via the lookup endpoint" do
    stub_request(:get, "https://repos.ecosyste.ms/api/v1/repositories/lookup?url=https://github.com/test/repo")
      .to_return(status: 200, headers: {'Content-Type' => 'application/json'}, body: {
        status: nil, default_branch: 'main', description: 'desc',
        stargazers_count: 5, fork: false, archived: false,
        icon_url: 'https://example.com/icon.png', size: 1234
      }.to_json)

    @repository.sync_details

    @repository.reload
    assert_equal 'main', @repository.default_branch
    assert_equal 5, @repository.stargazers_count
    assert_equal 1234, @repository.size
  end

  test "sync_details marks not_found on 404" do
    stub_request(:get, "https://repos.ecosyste.ms/api/v1/repositories/lookup?url=https://github.com/test/repo")
      .to_return(status: 404, headers: {'Content-Type' => 'application/json'}, body: {error: 'not found'}.to_json)

    @repository.sync_details

    assert_equal 'not_found', @repository.reload.status
  end

  test "sync_details ignores non-hash responses" do
    stub_request(:get, "https://repos.ecosyste.ms/api/v1/repositories/lookup?url=https://github.com/test/repo")
      .to_return(status: 200, headers: {'Content-Type' => 'application/json'}, body: '[{"name":"v1.0"}]')

    assert_nothing_raised { @repository.sync_details }

    assert_nil @repository.reload.size
  end

  test "sync_all syncs large repositories previously marked too_large" do
    Dir.mktmpdir do |source_dir|
      `git init #{source_dir} 2>&1`
      File.write("#{source_dir}/file.txt", "content")
      `cd #{source_dir} && git add . && git -c user.name="Test" -c user.email="test@test.com" commit -m "Initial commit" 2>&1`

      @repository.update!(status: 'too_large', size: 6_731_667)
      @repository.stubs(:sync_details)
      @repository.stubs(:fetch_head_sha).returns("abc123")
      @repository.stubs(:clone_repository).with(anything) do |dir|
        `git clone #{source_dir} #{File.join(dir, "repo")} 2>&1`
      end

      @repository.sync_all

      @repository.reload
      assert_nil @repository.status
      assert_equal 1, @repository.total_commits
    end
  end

  test "sync_all skips repositories whose hidden owner login differs in case" do
    Owner.create!(host: @host, login: 'Test', hidden: true)
    @repository.expects(:sync_details).never
    @repository.expects(:clone_repository).never

    @repository.sync_all
  end

  test "sync_all keeps totals for forks without storing their commits" do
    Dir.mktmpdir do |source_dir|
      `git init #{source_dir} 2>&1`
      File.write("#{source_dir}/file.txt", "content")
      `cd #{source_dir} && git add . && git -c user.name="Test" -c user.email="test@test.com" commit -m "Initial commit" 2>&1`
      head = `git -C #{source_dir} rev-parse HEAD`.strip
      @repository.stubs(:sync_details)
      @repository.stubs(:fetch_head_sha).returns(head)
      @repository.stubs(:clone_repository).with(anything) do |dir|
        `git clone #{source_dir} #{File.join(dir, "repo")} 2>&1`
      end

      @repository.update!(fork: true)
      @repository.sync_all
      @repository.reload
      assert_equal [1, head, 0], [@repository.total_commits, @repository.last_synced_commit, @repository.commits.count]

      @repository.update!(fork: false)
      @repository.sync_all
      assert_equal 1, @repository.reload.commits.count
    end
  end

  test "sync_all keeps totals for large single-author repos without storing their commits" do
    Dir.mktmpdir do |source_dir|
      `git init #{source_dir} 2>&1`
      File.write("#{source_dir}/file.txt", "content")
      `cd #{source_dir} && git add . && git -c user.name="Test" -c user.email="test@test.com" commit -m "Initial commit" 2>&1`
      @repository.stubs(:sync_details)
      @repository.stubs(:fetch_head_sha).returns("abc123")
      @repository.stubs(:clone_repository).with(anything) do |dir|
        `git clone #{source_dir} #{File.join(dir, "repo")} 2>&1`
      end

      @repository.stubs(:count_commits_internal).returns(total_commits: 60_000, total_committers: 2, dds: 0.01)
      @repository.sync_all
      assert_equal [60_000, 0], [@repository.reload.total_commits, @repository.commits.count]

      @repository.stubs(:count_commits_internal).returns(total_commits: 60_000, total_committers: 200, dds: 0.6)
      @repository.sync_all
      assert_equal 1, @repository.reload.commits.count
    end
  end

  test "sync_all clears stale status after a successful sync" do
    @repository.update!(status: 'too_large', last_synced_at: nil)
    @repository.stubs(:should_skip_sync?).returns(false)
    @repository.stubs(:fetch_head_sha).returns('abc123')
    @repository.stubs(:clone_repository)
    @repository.stubs(:count_commits_internal).returns(total_commits: 1, total_committers: 1)
    @repository.stubs(:sync_commits_batch).returns(1)

    @repository.sync_all

    @repository.reload
    assert_nil @repository.status
    assert_not_nil @repository.last_synced_at
    assert_includes Repository.visible, @repository
  end

  test "sync_all reraises transient clone errors for Sidekiq" do
    @repository.stubs(:should_skip_sync?).returns(false)
    @repository.stubs(:fetch_head_sha).returns(nil)
    @repository.stubs(:clone_repository).raises(
      Repository::TransientCloneError,
      'Failed to clone test/repo: HTTP 401'
    )

    error = assert_raises(Repository::TransientCloneError) do
      @repository.sync_all
    end

    assert_match(/HTTP 401/, error.message)
    assert_not_nil @repository.reload.last_synced_at
    assert_predicate @repository, :sync_pending?
  end

  test "sync_all correctly uses repo subdirectory after cloning" do
    Dir.mktmpdir do |source_dir|
      `git init #{source_dir} 2>&1`
      File.write("#{source_dir}/file.txt", "content")
      `cd #{source_dir} && git add . && git -c user.name="Test" -c user.email="test@test.com" commit -m "Initial commit" 2>&1`
      
      @repository.stubs(:git_clone_url).returns(source_dir)
      @repository.stubs(:fetch_head_sha).returns("abc123")
      @repository.stubs(:sync_details).returns(nil)
      
      @repository.stubs(:clone_repository).with(anything) do |dir|
        repo_path = File.join(dir, "repo")
        `git clone #{source_dir} #{repo_path} 2>&1`
      end
      
      assert_nothing_raised do
        @repository.sync_all
      end
      
      @repository.reload
      assert_not_nil @repository.total_commits
      assert_equal 1, @repository.total_commits
      assert_not_nil @repository.committers
    end
  end

  test "sync_all records zero counts for an empty repository" do
    Dir.mktmpdir do |source_dir|
      `git init #{source_dir} 2>&1`

      @repository.stubs(:git_clone_url).returns(source_dir)
      @repository.stubs(:should_skip_sync?).returns(false)
      @repository.stubs(:fetch_head_sha).returns(nil)

      @repository.sync_all

      @repository.reload
      assert_equal 0, @repository.total_commits
      assert_equal 0, @repository.total_committers
      assert_equal [], @repository.committers
      assert_not_nil @repository.last_synced_at
      refute_predicate @repository, :sync_pending?
    end
  end

  test "sync_commits_batch gets correct co-author data" do
    @repository.commits.delete_all
    
    Dir.mktmpdir do |dir|
      repo_dir = File.join(dir, "repo")
      `git init #{repo_dir} 2>&1`
      
      File.write("#{repo_dir}/file1.txt", "v1")
      `cd #{repo_dir} && git add . && git -c user.name="Main" -c user.email="main@example.com" commit -m "First commit

Co-authored-by: Claude <noreply@anthropic.com>" 2>&1`
      
      File.write("#{repo_dir}/file2.txt", "v2")
      `cd #{repo_dir} && git add . && git -c user.name="Main" -c user.email="main@example.com" commit -m "Second commit" 2>&1`
      
      commit_count = `cd #{repo_dir} && git log --oneline | wc -l`.strip.to_i
      assert_equal 2, commit_count, "Test repo should have 2 commits"
      
      result = @repository.sync_commits_batch(repo_dir)
      
      assert_not_nil result
      assert_equal 2, @repository.commits.count
      assert_equal 1, @repository.commits.with_co_author.count
      assert_equal "noreply@anthropic.com", @repository.commits.with_co_author.first.co_author_email
    end
  end

  test "sync_commits_batch adds new commits without rewriting stored ones" do
    @repository.commits.delete_all

    Dir.mktmpdir do |dir|
      repo_dir = File.join(dir, "repo")
      `git init #{repo_dir} 2>&1`
      commit = ->(name) do
        File.write("#{repo_dir}/#{name}.txt", name)
        `cd #{repo_dir} && git add . && git -c user.name="Main" -c user.email="main@example.com" commit -m "#{name}" 2>&1`
      end
      commit.call("first")
      commit.call("second")
      @repository.sync_commits_batch(repo_dir)

      # A row's physical location changes whenever Postgres rewrites it.
      locations = -> { @repository.commits.order(:id).pluck(:sha, Arel.sql("ctid::text")).to_h }
      stored = locations.call
      assert_equal 2, stored.size

      commit.call("third")
      @repository.sync_commits_batch(repo_dir)

      after = locations.call
      assert_equal 3, after.size
      assert_equal stored, after.slice(*stored.keys)
    end
  end

  def build_git_repo(dir, *names)
    repo_dir = File.join(dir, "repo")
    `git init #{repo_dir} 2>&1` unless File.directory?(repo_dir)
    names.each do |name|
      File.write("#{repo_dir}/#{name}.txt", name)
      `cd #{repo_dir} && git add . && git -c user.name="Main" -c user.email="main@example.com" commit -m "#{name}" 2>&1`
    end
    repo_dir
  end

  test "sync_commits_batch reads only the commits added since the last complete sync" do
    @repository.commits.delete_all

    Dir.mktmpdir do |dir|
      repo_dir = build_git_repo(dir, "first", "second")
      @repository.sync_commits_batch(repo_dir)
      head = `git -C #{repo_dir} rev-parse HEAD`.strip
      assert_equal head, @repository.reload.stored_commits_sha

      build_git_repo(dir, "third")
      Commit.expects(:insert_all).once.with { |rows, **| rows.map { |row| row[:message] } == ["third"] }
      @repository.sync_commits_batch(repo_dir)

      assert_equal `git -C #{repo_dir} rev-parse HEAD`.strip, @repository.reload.stored_commits_sha
    end
  end

  test "sync_commits_batch does nothing when HEAD has not moved" do
    @repository.commits.delete_all

    Dir.mktmpdir do |dir|
      repo_dir = build_git_repo(dir, "first")
      @repository.sync_commits_batch(repo_dir)

      Commit.expects(:insert_all).never
      @repository.expects(:commits).never
      assert_equal 0, @repository.sync_commits_batch(repo_dir)
    end
  end

  test "sync_commits_batch reads the whole history again after it is rewritten" do
    @repository.commits.delete_all

    Dir.mktmpdir do |dir|
      repo_dir = build_git_repo(dir, "first", "second")
      @repository.sync_commits_batch(repo_dir)

      `cd #{repo_dir} && git -c user.name="Main" -c user.email="main@example.com" commit --amend -m "second, reworded" 2>&1`
      build_git_repo(dir, "third")
      @repository.sync_commits_batch(repo_dir)

      messages = Commit.where(repository_id: @repository.id).pluck(:message)
      assert_includes messages, "second, reworded"
      assert_includes messages, "third"
      assert_equal `git -C #{repo_dir} rev-parse HEAD`.strip, @repository.reload.stored_commits_sha
    end
  end

  test "sync_commits_batch reads the whole history of a repository with no stored_commits_sha" do
    @repository.commits.delete_all

    Dir.mktmpdir do |dir|
      repo_dir = build_git_repo(dir, "first", "second")
      # As many rows as HEAD has commits, left behind by a history that was since rewritten.
      2.times { |i| create(:commit, repository: @repository, sha: i.to_s * 40) }

      @repository.sync_commits_batch(repo_dir)

      stored = Commit.where(repository_id: @repository.id).pluck(:sha)
      assert_empty `git -C #{repo_dir} rev-list HEAD`.split - stored
      assert_equal `git -C #{repo_dir} rev-parse HEAD`.strip, @repository.reload.stored_commits_sha
    end
  end

  test "sync_commits_batch resumes an unfinished read even after HEAD moves on" do
    @repository.commits.delete_all
    @repository.stubs(:commit_batch_size).returns(1)
    @repository.stubs(:sync_time_limit).returns(0)

    Dir.mktmpdir do |dir|
      repo_dir = build_git_repo(dir, "first", "second", "third")
      first_head = `git -C #{repo_dir} rev-parse HEAD`.strip

      @repository.sync_commits_batch(repo_dir)
      assert_nil @repository.reload.stored_commits_sha
      assert_equal [first_head, 1], [@repository.commits_scan_sha, @repository.commits_scan_offset]

      build_git_repo(dir, "fourth")
      head = `git -C #{repo_dir} rev-parse HEAD`.strip
      @repository.sync_commits_batch(repo_dir)
      assert_equal [first_head, 2], [@repository.reload.commits_scan_sha, @repository.commits_scan_offset]

      # The old target is finished as time runs out, which leaves the newer HEAD unread.
      @repository.sync_commits_batch(repo_dir)
      assert_equal [first_head, head, 0], @repository.reload.values_at(:stored_commits_sha, :commits_scan_sha, :commits_scan_offset)

      @repository.stubs(:sync_time_limit).returns(300)
      @repository.sync_commits_batch(repo_dir)

      assert_equal `git -C #{repo_dir} rev-parse HEAD`.strip, @repository.reload.stored_commits_sha
      assert_nil @repository.commits_scan_sha
      assert_equal %w[first fourth second third], Commit.where(repository_id: @repository.id).pluck(:message).sort
    end
  end

  test "sync_commits_batch redacts a committer hidden while a page was being stored" do
    @repository.commits.delete_all
    host = @repository.host
    @repository.define_singleton_method(:fetch_commits_paginated) do |*args|
      rows = super(*args)
      host.committers.create!(emails: ['main@example.com'], hidden: true)
      rows
    end

    Dir.mktmpdir do |dir|
      @repository.sync_commits_batch(build_git_repo(dir, "first"))

      assert_equal ['redacted <redacted>'], Commit.where(repository_id: @repository.id).pluck(:author)
    end
  end

  test "a pushed sync carries on an unfinished read when HEAD has not moved" do
    @repository.update_columns(last_synced_commit: "a" * 40, commits_scan_sha: "a" * 40, commits_scan_offset: 5)
    @repository.stubs(:should_skip_sync?).returns(false)
    @repository.stubs(:fetch_head_sha).returns("a" * 40)
    @repository.expects(:clone_repository).raises(Repository::CloneError, "stop here")

    @repository.sync_all(pushed: true)
  end

  test "a pushed sync returns early when HEAD has not moved and nothing is unread" do
    @repository.update_columns(last_synced_commit: "a" * 40, stored_commits_sha: "a" * 40)
    @repository.stubs(:should_skip_sync?).returns(false)
    @repository.stubs(:fetch_head_sha).returns("a" * 40)
    @repository.expects(:clone_repository).never

    @repository.sync_all(pushed: true)
  end

  test "a pushed sync reads commits that an earlier failed sync never stored" do
    @repository.update_columns(last_synced_commit: "a" * 40, stored_commits_sha: nil)
    @repository.stubs(:should_skip_sync?).returns(false)
    @repository.stubs(:fetch_head_sha).returns("a" * 40)
    @repository.expects(:clone_repository).raises(Repository::CloneError, "stop here")

    @repository.sync_all(pushed: true)
  end

  test "sync_commits_batch drops a marker for a read that is no longer needed" do
    @repository.commits.delete_all

    Dir.mktmpdir do |dir|
      repo_dir = build_git_repo(dir, "first")
      @repository.sync_commits_batch(repo_dir)
      @repository.update_columns(commits_scan_sha: "b" * 40, commits_scan_offset: 7)

      @repository.sync_commits_batch(repo_dir)

      assert_equal [nil, nil], @repository.reload.values_at(:commits_scan_sha, :commits_scan_offset)
    end
  end

  test "sync_commits_batch stores a new commit with an empty message" do
    @repository.commits.delete_all

    Dir.mktmpdir do |dir|
      repo_dir = build_git_repo(dir, "first")
      @repository.sync_commits_batch(repo_dir)

      `cd #{repo_dir} && git -c user.name="Main" -c user.email="main@example.com" commit --allow-empty --allow-empty-message -m "" 2>&1`
      @repository.sync_commits_batch(repo_dir)

      head = `git -C #{repo_dir} rev-parse HEAD`.strip
      assert_equal "", Commit.find_by!(repository_id: @repository.id, sha: head).message
      assert_equal head, @repository.reload.stored_commits_sha
    end
  end

  test "sync_commits_batch keeps stored_commits_sha when git cannot read the history" do
    @repository.commits.delete_all

    Dir.mktmpdir do |dir|
      repo_dir = build_git_repo(dir, "first")
      @repository.sync_commits_batch(repo_dir)
      stored = @repository.reload.stored_commits_sha
      build_git_repo(dir, "second")

      @repository.stubs(:fetch_commits_paginated).raises(Repository::SyncError, "git log failed")

      assert_raises(Repository::SyncError) { @repository.sync_commits_batch(repo_dir) }
      assert_equal stored, @repository.reload.stored_commits_sha
    end
  end

  test "counting and reading commits raise when git fails" do
    Dir.mktmpdir do |dir|
      assert_raises(Repository::SyncError) { @repository.count_commits_in_repo(dir) }
      assert_raises(Repository::SyncError) { @repository.fetch_commits_paginated(dir, 0, 10) }
    end
  end

  test "git_command times out when a child keeps its output open after git exits" do
    started = Time.now

    assert_raises(Repository::TimeoutError) do
      @repository.git_command("-c", "alias.linger=!sleep 30 &", "linger", timeout: 1)
    end

    assert_operator Time.now - started, :<, 10
  end

  test "sync_all with force clears stored_commits_sha before reading commits" do
    @repository.update_columns(stored_commits_sha: "a" * 40)
    @repository.stubs(:should_skip_sync?).returns(false)
    @repository.stubs(:clone_repository).raises(Repository::CloneError, "gone")

    @repository.sync_all(force: true)

    assert_nil @repository.reload.stored_commits_sha
  end

  test "git_command kills git and its children when it times out" do
    Dir.mktmpdir do |dir|
      pid_file = File.join(dir, "pid")
      started = Time.now

      assert_raises(Repository::TimeoutError) do
        @repository.git_command("-c", "alias.slow=!echo $$ > #{pid_file}; sleep 30", "slow", timeout: 1)
      end

      assert_operator Time.now - started, :<, 10
      pid = File.read(pid_file).to_i
      assert_operator pid, :>, 0
      alive = 20.times.any? do
        sleep 0.1
        begin
          Process.kill(0, pid)
          false
        rescue Errno::ESRCH
          true
        end
      end
      assert alive, "the process git started is still running"
    end
  end

  test "sync_all marks a repository too_large when the clone times out" do
    @repository.stubs(:should_skip_sync?).returns(false)
    @repository.stubs(:git_command).raises(Repository::TimeoutError, "git clone timed out after 60 seconds")

    @repository.sync_all

    assert_equal "too_large", @repository.reload.status
    assert_not_nil @repository.last_synced_at
  end

  test "count_commits_internal with wrong directory returns empty hash" do
    Dir.mktmpdir do |dir|
      result = @repository.count_commits_internal(dir)
      assert_equal({}, result)
    end
  end

  test "count_commits_internal returns zero counts for an empty git repository" do
    Dir.mktmpdir do |dir|
      `git init #{dir} 2>&1`

      result = @repository.count_commits_internal(dir)

      assert_equal 0, result[:total_commits]
      assert_equal 0, result[:total_committers]
      assert_equal [], result[:committers]
      assert_equal 0, result[:past_year_total_commits]
      assert_equal [], result[:past_year_committers]
    end
  end

  context 'owner_hidden?' do
    should 'return false when no owner record exists' do
      assert_equal false, @repository.owner_hidden?
    end

    should 'return false for repository with visible owner' do
      Owner.create!(host: @host, login: 'test', hidden: false)
      assert_equal false, @repository.owner_hidden?
    end

    should 'return true for repository with hidden owner' do
      Owner.create!(host: @host, login: 'test', hidden: true)
      assert_equal true, @repository.owner_hidden?
    end

    should 'return false for repository with nil hidden owner' do
      Owner.create!(host: @host, login: 'test', hidden: nil)
      assert_equal false, @repository.owner_hidden?
    end

    should 'return true when the hidden owner login differs in case' do
      Owner.create!(host: @host, login: 'Test', hidden: true)
      assert_equal true, @repository.owner_hidden?
    end

    should 'return true when a visible owner record with a different case also exists' do
      Owner.create!(host: @host, login: 'Test', hidden: true)
      Owner.create!(host: @host, login: 'test', hidden: false)
      assert_equal true, @repository.owner_hidden?
    end

    should 'return false for a hidden owner on another host' do
      other_host = Host.create!(name: 'gitlab.com', url: 'https://gitlab.com', kind: 'gitlab')
      Owner.create!(host: other_host, login: 'test', hidden: true)
      assert_equal false, @repository.owner_hidden?
    end
  end

  context 'owner_visible' do
    should 'exclude repositories whose hidden owner login differs in case' do
      Owner.create!(host: @host, login: 'Test', hidden: true)
      visible = Repository.create!(full_name: 'someone/repo', host: @host)

      assert_equal [visible], @host.repositories.owner_visible.to_a
    end
  end

  context 'hidden committer redaction' do
    setup do
      @host.committers.create!(emails: ['hidden@example.com'], hidden: true)
    end

    should 'drop hidden emails from committers list' do
      list = [
        { name: 'Keep', email: 'keep@example.com', login: nil, count: 5 },
        { name: 'Hide', email: 'hidden@example.com', login: nil, count: 1 }
      ]
      result = @repository.redact_committers(list)
      assert_equal ['keep@example.com'], result.map { |c| c[:email] }
    end

    should 'drop hidden emails from committers list with string keys' do
      list = [
        { 'name' => 'Keep', 'email' => 'keep@example.com', 'count' => 5 },
        { 'name' => 'Hide', 'email' => 'hidden@example.com', 'count' => 1 }
      ]
      result = @repository.redact_committers(list)
      assert_equal ['keep@example.com'], result.map { |c| c['email'] }
    end

    should 'redact author and committer strings on commits' do
      list = [
        { sha: 'a', author: 'Keep <keep@example.com>', committer: 'Keep <keep@example.com>' },
        { sha: 'b', author: 'Hide <hidden@example.com>', committer: 'Other <other@example.com>' },
        { sha: 'c', author: 'Other <other@example.com>', committer: 'Hide <hidden@example.com>' }
      ]
      result = @repository.redact_commits(list)
      assert_equal 'Keep <keep@example.com>', result[0][:author]
      assert_equal 'redacted <redacted>', result[1][:author]
      assert_equal 'Other <other@example.com>', result[1][:committer]
      assert_equal 'redacted <redacted>', result[2][:committer]
    end

    should 'return list unchanged when no hidden committers' do
      @host.committers.where(hidden: true).delete_all
      repo = Repository.create!(host: @host, full_name: 'other/repo')
      list = [{ sha: 'a', author: 'X <x@example.com>', committer: 'X <x@example.com>' }]
      assert_same list, repo.redact_commits(list)
    end

    should 'filter hidden emails from count_commits_internal output' do
      Dir.mktmpdir do |dir|
        `git init #{dir} 2>&1`
        File.write("#{dir}/f1", "1")
        `cd #{dir} && git add . && git -c user.name="Keep" -c user.email="keep@example.com" commit -m "one" 2>&1`
        File.write("#{dir}/f2", "2")
        `cd #{dir} && git add . && git -c user.name="Hide" -c user.email="hidden@example.com" commit -m "two" 2>&1`

        result = @repository.count_commits_internal(dir)
        emails = result[:committers].map { |c| c[:email] }
        assert_includes emails, 'keep@example.com'
        refute_includes emails, 'hidden@example.com'
      end
    end

    should 'redact hidden emails in parse_commit_output' do
      fields = ['sha1', '', 'Hide', 'hidden@example.com', 'Hide', 'hidden@example.com', '2020-01-01T00:00:00Z', 'msg']
      output = fields.join("\0") + "\0"
      result = @repository.parse_commit_output(output)
      assert_equal 'redacted <redacted>', result.first[:author]
      assert_equal 'redacted <redacted>', result.first[:committer]
    end
  end
end
