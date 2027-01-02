require "test_helper"

class CoAuthorFlowTest < ActiveSupport::TestCase
  def setup
    @host = Host.create!(name: 'github.com', url: 'https://github.com', kind: 'github')
    @repository = Repository.create!(host: @host, full_name: 'test/repo')
  end

  test "parse methods handle edge cases" do
    # Empty/nil cases
    assert_nil Commit.extract_co_author_from_message(nil)
    assert_nil Commit.extract_co_author_from_message("")
    assert_nil Commit.extract_co_author_from_message("Regular commit message")
    
    # Malformed cases (no angle brackets)
    assert_nil Commit.extract_co_author_from_message("Co-authored-by: Just a name")
    assert_nil Commit.extract_co_author_from_message("Co-authored-by: email@example.com")
    
    # Valid edge cases with proper format
    assert_equal "user@domain.co.uk", Commit.extract_co_author_from_message("Co-authored-by: Name <user@domain.co.uk>")
    assert_equal "user+tag@example.com", Commit.extract_co_author_from_message("Co-authored-by: Name <user+tag@example.com>")
    assert_equal "123@users.noreply.github.com", Commit.extract_co_author_from_message("Co-authored-by: User <123@users.noreply.github.com>")
  end

  test "statistics queries work correctly" do
    # Create test data
    messages = [
      "Fix A\n\nCo-authored-by: Claude <noreply@anthropic.com>",
      "Fix B\n\nCo-authored-by: Claude <noreply@anthropic.com>",
      "Fix C\n\nCo-authored-by: Assistant <assistant@ai.com>",
      "Solo commit",
      "Another solo commit"
    ]
    
    messages.each_with_index do |msg, i|
      @repository.commits.create!(
        sha: "sha#{i}",
        message: msg,
        timestamp: Time.now,
        author: "Dev <dev@example.com>",
        committer: "Dev <dev@example.com>",
        stats: [1, 2, 3]
      )
    end
    
    # Test statistics
    assert_equal 5, @repository.commits.count
    assert_equal 3, @repository.commits.with_co_author.count
    assert_equal 2, @repository.commits.where(co_author_email: 'noreply@anthropic.com').count
    assert_equal 1, @repository.commits.where(co_author_email: 'assistant@ai.com').count
    
    # Test grouping
    co_author_stats = @repository.commits
                                 .with_co_author
                                 .group(:co_author_email)
                                 .count
    
    assert_equal 2, co_author_stats['noreply@anthropic.com']
    assert_equal 1, co_author_stats['assistant@ai.com']
  end
end