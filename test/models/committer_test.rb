require "test_helper"

class CommitterTest < ActiveSupport::TestCase
  test "hidden defaults to false" do
    committer = create(:committer)
    assert_equal false, committer.hidden
  end

  test "hidden can be set to true" do
    committer = create(:committer, hidden: true)
    assert_equal true, committer.hidden
  end

  test "hidden can be set to false explicitly" do
    committer = create(:committer, hidden: false)
    assert_equal false, committer.hidden
  end

  test "find_or_create_for_identity creates an email-only committer" do
    host = create(:host)

    committer = Committer.find_or_create_for_identity(host: host, email: 'anon@example.com')

    assert committer.persisted?
    assert_nil committer.login
    assert_equal ['anon@example.com'], committer.emails
  end

  test "find_or_create_for_identity reuses an email-only committer on the same host" do
    host = create(:host)
    existing = create(:committer, :no_login, host: host, emails: ['anon@example.com'])

    assert_no_difference 'Committer.count' do
      committer = Committer.find_or_create_for_identity(host: host, email: 'anon@example.com')
      assert_equal existing, committer
    end
  end

  test "find_or_create_for_identity does not reuse an email from another host" do
    host = create(:host)
    other_host = create(:host)
    create(:committer, :no_login, host: other_host, emails: ['anon@example.com'])

    assert_difference 'Committer.count', 1 do
      Committer.find_or_create_for_identity(host: host, email: 'anon@example.com')
    end
  end

  test "find_or_create_for_identity adds a new email to an existing login" do
    host = create(:host)
    existing = create(:committer, host: host, login: 'alice', emails: ['old@example.com'])

    committer = Committer.find_or_create_for_identity(host: host, login: 'alice', email: 'new@example.com')

    assert_equal existing, committer
    assert_equal %w[old@example.com new@example.com], committer.emails
  end

  test "find_or_create_for_identity fills in the login on an email-only committer" do
    host = create(:host)
    existing = create(:committer, :no_login, host: host, emails: ['anon@example.com'])

    committer = Committer.find_or_create_for_identity(host: host, login: 'alice', email: 'anon@example.com')

    assert_equal existing, committer
    assert_equal 'alice', committer.login
    assert_equal 1, host.committers.count
  end

  test "find_or_create_for_identity merges separate login and email records" do
    host = create(:host)
    repository = create(:repository, host: host)
    login_committer = create(:committer, host: host, login: 'alice', emails: ['old@example.com'])
    email_committer = create(:committer, :no_login, host: host, emails: ['anon@example.com'], hidden: true)
    create(:contribution, committer: email_committer, repository: repository, commit_count: 7)

    committer = Committer.find_or_create_for_identity(host: host, login: 'alice', email: 'anon@example.com')

    assert_equal login_committer, committer
    assert_equal %w[old@example.com anon@example.com], committer.emails
    assert committer.hidden?
    assert_equal 7, committer.contributions.find_by(repository: repository).commit_count
    assert_nil Committer.find_by(id: email_committer.id)
    assert_equal 1, host.committers.count
  end

  test "find_or_create_for_identity returns nil without an identity" do
    host = create(:host)

    assert_nil Committer.find_or_create_for_identity(host: host)
    assert_nil Committer.find_or_create_for_identity(host: host, login: '', email: '')
  end
end
