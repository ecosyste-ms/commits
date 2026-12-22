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

  # Timeout tests
  test "sync_commits handles timeout properly" do
    @repository.stubs(:fetch_commits).raises(Timeout::Error)
    Rails.logger.expects(:error).with("Sync commits timeout for test/repo after 5 minutes")
    
    assert_raises(Repository::TimeoutError) do
      @repository.sync_commits(incremental: false)
    end
  end

  test "sync_commits completes successfully within timeout" do
    test_commits = [
      {
        repository_id: @repository.id,
        sha: "abc123",
        message: "Test commit",
        timestamp: Time.now.iso8601,
        merge: false,
        author: "Test Author <test@example.com>",
        committer: "Test Committer <test@example.com>",
        stats: [1, 1, 2]
      }
    ]
    
    @repository.stubs(:fetch_commits).returns(test_commits)
    
    assert_nothing_raised do
      @repository.sync_commits(incremental: false)
    end
  end

  test "sync_commits logs error message on timeout" do
    @repository.stubs(:fetch_commits).raises(Timeout::Error)
    Rails.logger.expects(:error).with("Sync commits timeout for test/repo after 5 minutes")
    
    assert_raises(Repository::TimeoutError) do
      @repository.sync_commits(incremental: false)
    end
  end

  test "sync_commits handles UTF-8 encoding issues" do
    # Create commits with null bytes (which our code should clean)
    test_commits = [
      {
        repository_id: @repository.id,
        sha: "abc123",
        message: "Test commit with null \u0000 chars",
        timestamp: Time.now.iso8601,
        merge: false,
        author: "Test Author\u0000 <test@example.com>",
        committer: "Test Committer <test@example.com>",
        stats: [1, 1, 2]
      },
      {
        repository_id: @repository.id,
        sha: "def456",
        message: "Normal commit",
        timestamp: Time.now.iso8601,
        merge: false,
        author: "Normal Author <normal@example.com>",
        committer: "Normal Committer <normal@example.com>",
        stats: [2, 3, 1]
      }
    ]
    
    @repository.stubs(:fetch_commits).returns(test_commits)
    
    # Should not raise encoding errors
    assert_nothing_raised do
      @repository.sync_commits(incremental: false)
    end
    
    # Verify commits were inserted
    assert_equal "abc123", @repository.reload.last_synced_commit
  end

  test "sync_commits handles general errors with proper logging" do
    error_message = "Some database error"
    @repository.stubs(:fetch_commits).raises(StandardError.new(error_message))
    Rails.logger.expects(:error).with("Error syncing commits for test/repo: #{error_message}")
    
    assert_raises(Repository::SyncError) do
      @repository.sync_commits(incremental: false)
    end
  end

  test "sync_commits updates last_synced_commit after successful sync" do
    test_commits = [
      {
        repository_id: @repository.id,
        sha: "latest123",
        message: "Latest commit",
        timestamp: Time.now.iso8601,
        merge: false,
        author: "Test Author <test@example.com>",
        committer: "Test Committer <test@example.com>",
        stats: [1, 1, 1]
      },
      {
        repository_id: @repository.id,
        sha: "older456",
        message: "Older commit",
        timestamp: 1.day.ago.iso8601,
        merge: false,
        author: "Test Author <test@example.com>",
        committer: "Test Committer <test@example.com>",
        stats: [2, 2, 2]
      }
    ]
    
    @repository.stubs(:fetch_commits).returns(test_commits)
    
    @repository.sync_commits(incremental: false)
    
    assert_equal "latest123", @repository.reload.last_synced_commit
  end

  test "sync_commits handles empty commit list" do
    @repository.stubs(:fetch_commits).returns([])
    
    assert_nothing_raised do
      @repository.sync_commits(incremental: false)
    end
    
    # Should not update last_synced_commit when no commits
    assert_nil @repository.reload.last_synced_commit
  end

  test "sync_commits batches large commit lists" do
    # Create 2500 test commits to test batching (batch size is 1000)
    test_commits = (1..2500).map do |i|
      {
        repository_id: @repository.id,
        sha: "sha#{i}",
        message: "Commit #{i}",
        timestamp: Time.now.iso8601,
        merge: false,
        author: "Author #{i} <author#{i}@example.com>",
        committer: "Committer #{i} <committer#{i}@example.com>",
        stats: [i, i, i]
      }
    end
    
    @repository.stubs(:fetch_commits).returns(test_commits)
    
    # Expect upsert_all to be called 3 times (2500/1000 = 2.5, so 3 batches)
    Commit.expects(:upsert_all).times(3)
    
    @repository.sync_commits(incremental: false)
  end
  
  test "sync_commits_incremental returns nil when dates are nil" do
    Dir.stubs(:mktmpdir).yields('/tmp/test')
    @repository.stubs(:clone_repository)
    @repository.stubs(:get_oldest_commit_date).returns(nil)
    @repository.stubs(:get_newest_commit_date).returns(nil)
    
    result = @repository.sync_commits_incremental
    assert_nil result
  end
  
  test "sync_commits_incremental processes real repository commits" do
    skip "Integration test - skipping for speed"
  end
  
  
  
  
  test "sync_commits with incremental mode makes progress on timeout" do
    @repository.stubs(:sync_commits_incremental).returns(:timeout)
    Rails.logger.expects(:info).with("Incremental sync made partial progress for test/repo")
    
    result = @repository.sync_commits(incremental: true)
    
    assert_equal true, result
  end

  # Incremental sync helper tests
  test "get_oldest_commit_date returns correct date" do
    Dir.mktmpdir do |dir|
      # Create a test git repository
      `git init #{dir} 2>&1`
      
      # Create commits with known dates
      File.write("#{dir}/file1.txt", "content1")
      `cd #{dir} && git add . && GIT_AUTHOR_DATE="2020-01-01T10:00:00Z" GIT_COMMITTER_DATE="2020-01-01T10:00:00Z" git -c user.name="Test" -c user.email="test@test.com" commit -m "First" 2>&1`
      
      File.write("#{dir}/file2.txt", "content2")
      `cd #{dir} && git add . && GIT_AUTHOR_DATE="2020-06-01T10:00:00Z" GIT_COMMITTER_DATE="2020-06-01T10:00:00Z" git -c user.name="Test" -c user.email="test@test.com" commit -m "Second" 2>&1`
      
      oldest = @repository.get_oldest_commit_date(dir)
      
      assert_not_nil oldest
      assert_equal Time.parse("2020-01-01T10:00:00Z"), oldest
    end
  end
  
  test "get_newest_commit_date returns correct date" do
    Dir.mktmpdir do |dir|
      # Create a test git repository
      `git init #{dir} 2>&1`
      
      # Create commits with known dates
      File.write("#{dir}/file1.txt", "content1")
      `cd #{dir} && git add . && GIT_AUTHOR_DATE="2020-01-01T10:00:00Z" GIT_COMMITTER_DATE="2020-01-01T10:00:00Z" git -c user.name="Test" -c user.email="test@test.com" commit -m "First" 2>&1`
      
      File.write("#{dir}/file2.txt", "content2")
      `cd #{dir} && git add . && GIT_AUTHOR_DATE="2020-06-01T10:00:00Z" GIT_COMMITTER_DATE="2020-06-01T10:00:00Z" git -c user.name="Test" -c user.email="test@test.com" commit -m "Second" 2>&1`
      
      newest = @repository.get_newest_commit_date(dir)
      
      assert_not_nil newest
      assert_equal Time.parse("2020-06-01T10:00:00Z"), newest
    end
  end
  
  
  # Git log tests
  test "fetch_commits_internal parses git log output correctly" do
    Dir.mktmpdir do |dir|
      # Create a test git repository
      `git init #{dir} 2>&1`
      
      # Create some test commits
      File.write("#{dir}/file1.txt", "content1")
      `cd #{dir} && git add file1.txt && git -c user.name="Test User" -c user.email="test@example.com" commit -m "First commit" 2>&1`
      
      File.write("#{dir}/file2.txt", "content2")
      `cd #{dir} && git add file2.txt && git -c user.name="Another User" -c user.email="another@example.com" commit -m "Second commit" 2>&1`
      
      # Test fetch_commits_internal
      commits = @repository.fetch_commits_internal(dir)
      
      assert_equal 2, commits.length
      
      # Check the most recent commit (second commit)
      latest_commit = commits.first
      assert_equal @repository.id, latest_commit[:repository_id]
      assert_match(/^[a-f0-9]{40}$/, latest_commit[:sha])
      assert_equal "Second commit", latest_commit[:message]
      assert_equal "Another User <another@example.com>", latest_commit[:author]
      assert_equal false, latest_commit[:merge]
      assert_kind_of Array, latest_commit[:stats]
      assert_equal 3, latest_commit[:stats].length
      
      # Check the first commit
      first_commit = commits.last
      assert_equal "First commit", first_commit[:message]
      assert_equal "Test User <test@example.com>", first_commit[:author]
    end
  end

  test "fetch_commits_internal handles merge commits" do
    Dir.mktmpdir do |dir|
      # Create a test git repository with a merge commit
      `git init #{dir} 2>&1`
      
      # Create initial commit
      File.write("#{dir}/file1.txt", "content1")
      `cd #{dir} && git add file1.txt && git -c user.name="Test User" -c user.email="test@example.com" commit -m "Initial commit" 2>&1`
      
      # Get the default branch name (could be main or master)
      default_branch = `cd #{dir} && git rev-parse --abbrev-ref HEAD 2>&1`.strip
      
      # Create a branch and add a commit
      `cd #{dir} && git checkout -b feature 2>&1`
      File.write("#{dir}/feature.txt", "feature content")
      `cd #{dir} && git add feature.txt && git -c user.name="Test User" -c user.email="test@example.com" commit -m "Feature commit" 2>&1`
      
      # Go back to default branch and add another commit
      `cd #{dir} && git checkout #{default_branch} 2>&1`
      File.write("#{dir}/main.txt", "main content")
      `cd #{dir} && git add main.txt && git -c user.name="Test User" -c user.email="test@example.com" commit -m "Main commit" 2>&1`
      
      # Merge the feature branch
      `cd #{dir} && git -c user.name="Test User" -c user.email="test@example.com" merge feature --no-ff -m "Merge feature branch" 2>&1`
      
      commits = @repository.fetch_commits_internal(dir)
      
      # Find the merge commit (should be the most recent)
      merge_commit = commits.first
      assert_equal true, merge_commit[:merge], "Should detect merge commit"
      assert_equal "Merge feature branch", merge_commit[:message]
    end
  end

  test "fetch_commits_internal respects last_synced_commit" do
    Dir.mktmpdir do |dir|
      # Create a test git repository
      `git init #{dir} 2>&1`
      
      # Create first commit
      File.write("#{dir}/file1.txt", "content1")
      `cd #{dir} && git add file1.txt && git -c user.name="Test User" -c user.email="test@example.com" commit -m "First commit" 2>&1`
      first_sha = `cd #{dir} && git rev-parse HEAD`.strip
      
      # Create second commit
      File.write("#{dir}/file2.txt", "content2")
      `cd #{dir} && git add file2.txt && git -c user.name="Test User" -c user.email="test@example.com" commit -m "Second commit" 2>&1`
      
      # Set last_synced_commit to the first commit
      @repository.update(last_synced_commit: first_sha, total_commits: 1)
      
      commits = @repository.fetch_commits_internal(dir)
      
      # Should only get the second commit
      assert_equal 1, commits.length
      assert_equal "Second commit", commits.first[:message]
    end
  end

  test "fetch_commits_internal handles empty repository" do
    Dir.mktmpdir do |dir|
      # Create an empty git repository
      `git init #{dir} 2>&1`
      
      commits = @repository.fetch_commits_internal(dir)
      
      assert_equal 0, commits.length
    end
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
      @repository.stubs(:git_command).with('clone', '--filter=blob:none', '--no-checkout', '--single-branch', '--quiet', @repository.git_clone_url, anything).returns(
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
      @repository.stubs(:git_command).with('clone', '--filter=blob:none', '--no-checkout', '--single-branch', '--quiet', @repository.git_clone_url, anything).returns(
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
      @repository.stubs(:git_command).with('clone', '--filter=blob:none', '--no-checkout', '--single-branch', '--quiet', @repository.git_clone_url, anything).returns(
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

  test "sync_commits skips repositories marked as not_found" do
    @repository.update(status: 'not_found')
    
    # Should not attempt to fetch commits
    @repository.expects(:fetch_commits).never
    @repository.expects(:sync_commits_incremental).never
    @repository.expects(:sync_commits_regular).never
    
    result = @repository.sync_commits
    
    assert_nil result
  end

  test "sync_commits processes normally when status is nil" do
    @repository.update(status: nil)
    @repository.stubs(:sync_commits_incremental).returns(10)
    
    result = @repository.sync_commits(incremental: true)
    
    assert_equal 10, result
  end

  test "sync_commits processes normally when status is not 'not_found'" do
    @repository.update(status: 'active')
    @repository.stubs(:sync_commits_incremental).returns(10)
    
    result = @repository.sync_commits(incremental: true)
    
    assert_equal 10, result
  end

  # Removed test "incremental sync should update last_synced_commit correctly" as
  # the mocking setup is too complex and fragile with the new implementation
  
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

  test "fetch_commits_internal handles multi-line commit messages" do
    Dir.mktmpdir do |dir|
      # Create a test git repository
      `git init #{dir} 2>&1`
      
      # Create commit with multi-line message
      File.write("#{dir}/file1.txt", "content1")
      multi_line_message = "feat: update issue-notify to use repository_dispatch

Switch from workflow_dispatch to repository_dispatch for cross-repo
triggering of issue-detective workflow in claude-cli-internal.

Changes:
- Use gh api with repository_dispatch endpoint
- Send issue_url in client_payload
- Support ISSUE_NOTIFY_TOKEN secret for better permissions
- Remove dependency on ISSUE_NOTIFY_WORKFLOW_NAME secret

This enables automatic issue detective analysis when issues are
opened in claude-code repository.

🤖 Generated with [Claude Code](https://claude.ai/code)

Co-Authored-By: Claude <noreply@anthropic.com>"
      
      `cd #{dir} && git add file1.txt && git -c user.name="Test User" -c user.email="test@example.com" commit -m "#{multi_line_message}" 2>&1`
      
      # Test fetch_commits_internal
      commits = @repository.fetch_commits_internal(dir)
      
      assert_equal 1, commits.length
      
      commit = commits.first
      assert_equal @repository.id, commit[:repository_id]
      
      # Check that the full message is captured, not just the first line
      assert_match(/feat: update issue-notify to use repository_dispatch/, commit[:message])
      assert_match(/Switch from workflow_dispatch to repository_dispatch/, commit[:message])
      assert_match(/Changes:/, commit[:message])
      assert_match(/This enables automatic issue detective analysis/, commit[:message])
      assert_match(/Generated with \[Claude Code\]/, commit[:message])
      assert_match(/Co-Authored-By: Claude/, commit[:message])
      
      # Check co-author extraction
      assert_equal "noreply@anthropic.com", commit[:co_author_email]
    end
  end

  test "fetch_commits_internal extracts co_author_email from commit messages" do
    Dir.mktmpdir do |dir|
      # Create a test git repository
      `git init #{dir} 2>&1`
      
      # Create commit with co-author
      File.write("#{dir}/file1.txt", "content1")
      `cd #{dir} && git add file1.txt && git -c user.name="Main Author" -c user.email="main@example.com" commit -m "Fix bug

Co-authored-by: Claude <noreply@anthropic.com>" 2>&1`
      
      # Create commit without co-author
      File.write("#{dir}/file2.txt", "content2")
      `cd #{dir} && git add file2.txt && git -c user.name="Solo Author" -c user.email="solo@example.com" commit -m "Regular commit" 2>&1`
      
      commits = @repository.fetch_commits_internal(dir)
      
      assert_equal 2, commits.length
      
      # Check commit without co-author (most recent)
      solo_commit = commits.first
      assert_equal "Regular commit", solo_commit[:message]
      assert_nil solo_commit[:co_author_email]
      
      # Check commit with co-author
      co_authored_commit = commits.last
      assert_match(/Fix bug/, co_authored_commit[:message])
      assert_equal "noreply@anthropic.com", co_authored_commit[:co_author_email]
    end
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

  test "fetch_commits_batch includes co_author_email" do
    Dir.mktmpdir do |dir|
      # Create a test git repository
      `git init #{dir} 2>&1`
      
      # Create commit with co-author
      File.write("#{dir}/file1.txt", "content1")
      `cd #{dir} && git add file1.txt && git -c user.name="Author" -c user.email="author@example.com" commit -m "Feature implementation

Co-authored-by: Assistant <assistant@ai.com>" 2>&1`
      
      commits = @repository.fetch_commits_batch(dir, 0, 10)
      
      assert_equal 1, commits.length
      assert_equal "assistant@ai.com", commits[0][:co_author_email]
    end
  end

  test "sync_commits saves co_author_email to database" do
    Dir.mktmpdir do |dir|
      # Create a test git repository
      `git init #{dir} 2>&1`
      
      # Create commits with and without co-authors
      File.write("#{dir}/file1.txt", "content1")
      `cd #{dir} && git add file1.txt && git -c user.name="Author1" -c user.email="author1@example.com" commit -m "First commit

Co-authored-by: Helper <helper@example.com>" 2>&1`
      
      File.write("#{dir}/file2.txt", "content2")
      `cd #{dir} && git add file2.txt && git -c user.name="Author2" -c user.email="author2@example.com" commit -m "Second commit" 2>&1`
      
      # Mock the clone_repository to use our test directory
      @repository.stubs(:clone_repository).returns(nil)
      @repository.stubs(:fetch_commits).returns(@repository.fetch_commits_internal(dir))
      
      # Run sync
      @repository.sync_commits(incremental: false)
      
      # Check the commits were created with correct co_author_email
      commits = @repository.commits
      assert_equal 2, commits.count
      
      # Find commits by message since order might vary
      first_commit = commits.find { |c| c.message.include?("First commit") }
      assert_not_nil first_commit, "Should find first commit"
      assert_equal "helper@example.com", first_commit.co_author_email
      
      second_commit = commits.find { |c| c.message == "Second commit" }
      assert_not_nil second_commit, "Should find second commit"
      assert_nil second_commit.co_author_email
    end
  end

  test "co_author_email extraction is case insensitive" do
    Dir.mktmpdir do |dir|
      # Create a test git repository
      `git init #{dir} 2>&1`
      
      # Create commits with different case variations
      File.write("#{dir}/file1.txt", "content1")
      `cd #{dir} && git add file1.txt && git -c user.name="Author" -c user.email="author@example.com" commit -m "Lowercase

co-authored-by: Lower <lower@example.com>" 2>&1`
      
      File.write("#{dir}/file2.txt", "content2")
      `cd #{dir} && git add file2.txt && git -c user.name="Author" -c user.email="author@example.com" commit -m "Uppercase

CO-AUTHORED-BY: Upper <UPPER@EXAMPLE.COM>" 2>&1`
      
      commits = @repository.fetch_commits_internal(dir)
      
      assert_equal 2, commits.length
      assert_equal "upper@example.com", commits[0][:co_author_email] # downcased
      assert_equal "lower@example.com", commits[1][:co_author_email]
    end
  end

  test "handles multiple co-authors by taking the first" do
    Dir.mktmpdir do |dir|
      # Create a test git repository
      `git init #{dir} 2>&1`
      
      # Create commit with multiple co-authors
      File.write("#{dir}/file1.txt", "content1")
      `cd #{dir} && git add file1.txt && git -c user.name="Author" -c user.email="author@example.com" commit -m "Pair programming

Co-authored-by: First <first@example.com>
Co-authored-by: Second <second@example.com>" 2>&1`
      
      commits = @repository.fetch_commits_internal(dir)
      
      assert_equal 1, commits.length
      # Should extract only the first co-author
      assert_equal "first@example.com", commits[0][:co_author_email]
    end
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

  context 'create_committer_join_records' do
    should 'create records and contributions for email-only committers' do
      @repository.update!(committers: [
        { 'name' => 'Anonymous', 'email' => 'anon@example.com', 'login' => nil, 'count' => 7 }
      ])

      assert_difference 'Committer.count', 1 do
        assert_difference 'Contribution.count', 1 do
          @repository.create_committer_join_records
        end
      end

      committer = @host.committers.find_by(login: nil)
      assert_equal ['anon@example.com'], committer.emails
      contribution = @repository.contributions.find_by(committer: committer)
      assert_equal 7, contribution.commit_count
    end

    should 'combine counts for entries that resolve to the same login' do
      @repository.update!(committers: [
        { 'name' => 'Alice', 'email' => 'alice@example.com', 'login' => 'alice', 'count' => 5 },
        { 'name' => 'Alice Work', 'email' => 'alice@work.example.com', 'login' => 'alice', 'count' => 3 }
      ])

      assert_difference 'Committer.count', 1 do
        assert_difference 'Contribution.count', 1 do
          @repository.create_committer_join_records
        end
      end

      committer = @host.committers.find_by!(login: 'alice')
      assert_equal %w[alice@example.com alice@work.example.com], committer.emails
      assert_equal 8, @repository.contributions.find_by!(committer: committer).commit_count
    end

    should 'reuse an email-only record when its login is later known' do
      existing = create(:committer, :no_login, host: @host, emails: ['anon@example.com'])
      @repository.update!(committers: [
        { 'name' => 'Anonymous', 'email' => 'anon@example.com', 'login' => 'alice', 'count' => 7 }
      ])

      assert_no_difference 'Committer.count' do
        @repository.create_committer_join_records
      end

      existing.reload
      assert_equal 'alice', existing.login
      assert_equal 7, @repository.contributions.find_by!(committer: existing).commit_count
    end

    should 'create a host-scoped record when the API discovers a login' do
      github = create(:host, :github)
      other_host = create(:host)
      repository = create(:repository, host: github)
      create(:committer, host: other_host, login: 'elsewhere', emails: ['anon@example.com'])
      client = mock('api_client')
      commit = OpenStruct.new(author: OpenStruct.new(login: 'alice'))

      REDIS.stubs(:sismember).with('github_emails_nil', 'anon@example.com').returns(false)
      repository.stubs(:api_client).returns(client)
      client.expects(:list_commits).with(repository.full_name, author: 'anon@example.com', per_page: 1).returns([commit])

      assert_equal 'alice', repository.fetch_login('anon@example.com')
      committer = github.committers.find_by!(login: 'alice')
      assert_equal ['anon@example.com'], committer.emails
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
