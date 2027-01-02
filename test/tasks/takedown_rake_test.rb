require "test_helper"
require "rake"

class TakedownRakeTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("takedown:hide_user")
    @host = create(:host, :github)
  end

  teardown do
    ENV.delete('LOGIN')
    ENV.delete('HOST')
    ENV.delete('EMAIL')
  end

  test "hide_user marks owner and committer hidden and destroys repositories" do
    owner = create(:owner, host: @host, login: 'someuser')
    committer = create(:committer, host: @host, login: 'someuser')
    repo = create(:repository, host: @host, full_name: 'someuser/thing', owner: 'someuser')
    other = create(:repository, host: @host, full_name: 'other/thing', owner: 'other')

    ENV['LOGIN'] = 'someuser'
    capture_io { Rake::Task["takedown:hide_user"].execute }

    assert owner.reload.hidden?
    assert committer.reload.hidden?
    assert_nil Repository.find_by(id: repo.id)
    refute_nil Repository.find_by(id: other.id)
  end

  test "hide_user scrubs the user's commits stored for other owners' repositories" do
    create(:committer, host: @host, login: 'someuser', emails: ['some@example.com'])
    other = create(:repository, host: @host, full_name: 'other/thing', owner: 'other', committers: [
      { 'name' => 'Some', 'email' => 'some@example.com', 'count' => 1 },
      { 'name' => 'Keep', 'email' => 'keep@example.com', 'count' => 5 }
    ])
    theirs = create(:commit, repository: other, sha: 'aaa', author: 'Some <some@example.com>', committer: 'Some <some@example.com>')
    kept = create(:commit, repository: other, sha: 'bbb', author: 'Keep <keep@example.com>', committer: 'Keep <keep@example.com>')

    ENV['LOGIN'] = 'someuser'
    capture_io { Rake::Task["takedown:hide_user"].execute }

    assert_equal 'redacted <redacted>', theirs.reload.author
    assert_equal 'Keep <keep@example.com>', kept.reload.author
    assert_equal ['keep@example.com'], other.reload.committers.map { |c| c['email'] }
  end

  test "hide_user scrubs each field on its own and every address the user has" do
    create(:committer, host: @host, login: 'someuser', emails: ['some@example.com', 'alt@example.com'])
    other = create(:repository, host: @host, full_name: 'other/thing', owner: 'other', committers: [
      { 'name' => 'Some', 'email' => 'some@example.com', 'count' => 1 },
      { 'name' => 'Alt', 'email' => 'alt@example.com', 'count' => 1 }
    ])
    mixed = create(:commit, repository: other, sha: 'aaa', author: 'Some <some@example.com>', committer: 'Keep <keep@example.com>')
    alt = create(:commit, repository: other, sha: 'bbb', author: 'Keep <keep@example.com>', committer: 'Alt <alt@example.com>')
    mixed.update_columns(updated_at: 1.day.ago)

    ENV['LOGIN'] = 'someuser'
    capture_io { Rake::Task["takedown:hide_user"].execute }

    assert_equal ['redacted <redacted>', 'Keep <keep@example.com>'], mixed.reload.values_at(:author, :committer)
    assert_equal ['Keep <keep@example.com>', 'redacted <redacted>'], alt.reload.values_at(:author, :committer)
    assert_operator mixed.updated_at, :>, 1.minute.ago
  end

  test "scrub_commits reaches commits in repositories whose summary does not list the committer" do
    create(:committer, host: @host, emails: ['hide@example.com'], hidden: true)
    repo = create(:repository, host: @host, full_name: 'org/thing', committers: [
      { 'name' => 'Keep', 'email' => 'keep@example.com', 'count' => 5 }
    ])
    elsewhere = create(:repository, host: create(:host, name: 'Other', url: 'https://other.example'), full_name: 'org/thing')
    committed = create(:commit, repository: repo, sha: 'aaa', author: 'Keep <keep@example.com>', committer: 'Hide <hide@example.com>')
    other_host = create(:commit, repository: elsewhere, sha: 'bbb', author: 'Hide <hide@example.com>', committer: 'Hide <hide@example.com>')

    out, _ = capture_io { Rake::Task["takedown:scrub_commits"].execute }

    assert_equal ['Keep <keep@example.com>', 'redacted <redacted>'], committed.reload.values_at(:author, :committer)
    assert_equal 'Hide <hide@example.com>', other_host.reload.author
    assert_match(/scrubbed 1 commit rows/, out)
  end

  test "hide_committer hides the existing profile whatever the capitalisation, with its other addresses" do
    existing = create(:committer, host: @host, login: 'someone', emails: ['User@example.com', 'second@example.com'])
    repo = create(:repository, host: @host, full_name: 'org/thing', committers: [
      { 'name' => 'Keep', 'email' => 'keep@example.com', 'count' => 5 }
    ], past_year_committers: [
      { 'name' => 'Second', 'email' => 'second@example.com', 'count' => 1 }
    ])
    commit = create(:commit, repository: repo, sha: 'aaa', author: 'Second <second@example.com>', committer: 'Keep <keep@example.com>')

    ENV['EMAIL'] = 'user@example.com'
    capture_io { Rake::Task["takedown:hide_committer"].execute }

    assert existing.reload.hidden?
    assert_equal 1, @host.committers.count
  end

  test "hide_committer hides every profile that holds the address" do
    older = create(:committer, host: @host, login: 'older', emails: ['User@example.com'])
    exact = create(:committer, host: @host, login: 'exact', emails: ['user@example.com', 'second@example.com'])

    ENV['EMAIL'] = 'user@example.com'
    capture_io { Rake::Task["takedown:hide_committer"].execute }

    assert older.reload.hidden?
    assert exact.reload.hidden?
  end

  test "hide_committer scrubs an address listed only in the past-year summary" do
    repo = create(:repository, host: @host, full_name: 'org/recent', committers: [
      { 'name' => 'Keep', 'email' => 'keep@example.com', 'count' => 5 }
    ], past_year_committers: [
      { 'name' => 'Second', 'email' => 'second@example.com', 'count' => 1 }
    ])
    commit = create(:commit, repository: repo, sha: 'ccc', author: 'Second <second@example.com>', committer: 'Keep <keep@example.com>')

    ENV['EMAIL'] = 'second@example.com'
    capture_io { Rake::Task["takedown:hide_committer"].execute }

    assert_equal [], repo.reload.past_year_committers
    assert_equal [], repo.reload.past_year_committers
    assert_equal 'redacted <redacted>', commit.reload.author
  end

  test "hide_user creates a hidden owner when none exists" do
    ENV['LOGIN'] = 'newuser'
    capture_io { Rake::Task["takedown:hide_user"].execute }

    owner = @host.owners.find_by('lower(login) = ?', 'newuser')
    refute_nil owner
    assert owner.hidden?
  end

  test "hide_user aborts without LOGIN" do
    assert_raises(SystemExit) do
      capture_io { Rake::Task["takedown:hide_user"].execute }
    end
  end

  test "hide_committer creates hidden committer and scrubs existing data" do
    repo = create(:repository, host: @host, full_name: 'org/thing', committers: [
      { 'name' => 'Keep', 'email' => 'keep@example.com', 'count' => 5 },
      { 'name' => 'Hide', 'email' => 'hide@example.com', 'count' => 1 }
    ], past_year_committers: [
      { 'name' => 'Hide', 'email' => 'hide@example.com', 'count' => 1 }
    ])
    other = create(:repository, host: @host, full_name: 'org/other', committers: [
      { 'name' => 'Keep', 'email' => 'keep@example.com', 'count' => 5 }
    ])
    create(:commit, repository: repo, sha: 'aaa', author: 'Hide <hide@example.com>', committer: 'Hide <hide@example.com>')
    create(:commit, repository: repo, sha: 'bbb', author: 'Keep <keep@example.com>', committer: 'Keep <keep@example.com>')

    ENV['EMAIL'] = 'hide@example.com'
    out, _ = capture_io { Rake::Task["takedown:hide_committer"].execute }
    assert_match "scrubbed 1 repositories", out

    committer = @host.committers.email('hide@example.com').first
    refute_nil committer
    assert committer.hidden?
    assert Contribution.exists?(repository_id: repo.id, committer_id: committer.id)

    repo.reload
    assert_equal ['keep@example.com'], repo.committers.map { |c| c['email'] }
    assert_equal [], repo.past_year_committers
    assert_equal 'redacted <redacted>', repo.commits.find_by(sha: 'aaa').author
    assert_equal 'Keep <keep@example.com>', repo.commits.find_by(sha: 'bbb').author

    refute Contribution.exists?(repository_id: other.id, committer_id: committer.id)
  end

  test "hide_committer marks existing committer hidden" do
    existing = create(:committer, host: @host, login: nil, emails: ['hide@example.com'], hidden: false)

    ENV['EMAIL'] = 'hide@example.com'
    capture_io { Rake::Task["takedown:hide_committer"].execute }

    assert existing.reload.hidden?
  end

  test "hide_committer aborts without EMAIL" do
    assert_raises(SystemExit) do
      capture_io { Rake::Task["takedown:hide_committer"].execute }
    end
  end
end
