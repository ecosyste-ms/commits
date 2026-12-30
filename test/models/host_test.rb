require "test_helper"

class HostTest < ActiveSupport::TestCase
  test 'domain lookups reflect host creation, URL changes and removal' do
    assert_nil Host.find_by_domain('old.example.org')
    host = create(:host, url: 'https://old.example.org:8443/git')
    assert_equal host, Host.find_by_domain('old.example.org')
    host.update!(url: 'https://new.example.org')
    assert_nil Host.find_by_domain('old.example.org')
    assert_equal host, Host.find_by_domain('new.example.org')
    host.destroy!
    assert_nil Host.find_by_domain('new.example.org')
  end

  context 'associations' do
    should have_many(:repositories)
  end

  context 'validations' do
    should validate_presence_of(:url)
    should validate_presence_of(:name)
    should validate_presence_of(:kind)
    should validate_uniqueness_of(:name).case_insensitive
  end

  context 'status methods' do
    should 'return true for online? when online is true' do
      host = create(:host, online: true)
      assert host.online?
    end

    should 'return false for online? when online is false' do
      host = create(:host, online: false)
      assert_not host.online?
    end

    should 'return true for can_be_indexed? when online and can_crawl_api' do
      host = create(:host, online: true, can_crawl_api: true)
      assert host.can_be_indexed?
    end

    should 'return false for can_be_indexed? when offline' do
      host = create(:host, online: false, can_crawl_api: true)
      assert_not host.can_be_indexed?
    end

    should 'return false for can_be_indexed? when api blocked' do
      host = create(:host, online: true, can_crawl_api: false)
      assert_not host.can_be_indexed?
    end

    should 'return "Online" for status_display when online' do
      host = create(:host, online: true)
      assert_equal 'Online', host.status_display
    end

    should 'return "Offline" for status_display when offline' do
      host = create(:host, online: false)
      assert_equal 'Offline', host.status_display
    end
  end

  context 'scopes' do
    should 'return only indexable hosts in indexable scope' do
      indexable_host = create(:host, online: true, can_crawl_api: true)
      offline_host = create(:host, :offline)
      blocked_host = create(:host, :api_blocked)

      indexable_hosts = Host.indexable

      assert_includes indexable_hosts, indexable_host
      assert_not_includes indexable_hosts, offline_host
      assert_not_includes indexable_hosts, blocked_host
    end
  end

  context 'sync methods' do
    should 'not sync repositories when host cannot be indexed' do
      host = create(:host, :offline)
      
      result = host.sync_recently_updated_repositories_async
      
      assert_nil result
    end
  end

  context 'find_by_name' do
    should 'find host by exact name' do
      host = Host.create!(name: 'GitHub', url: 'https://github.com', kind: 'github')
      assert_equal host, Host.find_by_name('GitHub')
    end

    should 'find host case-insensitively' do
      host = Host.create!(name: 'GitHub', url: 'https://github.com', kind: 'github')
      assert_equal host, Host.find_by_name('github')
      assert_equal host, Host.find_by_name('GITHUB')
    end

    should 'fall back to domain lookup' do
      host = Host.create!(name: 'GitHub', url: 'https://github.com', kind: 'github')
      assert_equal host, Host.find_by_name('github.com')
    end

    should 'return nil for blank name' do
      assert_nil Host.find_by_name('')
      assert_nil Host.find_by_name(nil)
    end

    should 'return nil for non-existent name' do
      assert_nil Host.find_by_name('nonexistent')
    end
  end

  context 'find_by_name!' do
    should 'find host by name' do
      host = Host.create!(name: 'GitHub', url: 'https://github.com', kind: 'github')
      assert_equal host, Host.find_by_name!('GitHub')
    end

    should 'raise RecordNotFound for non-existent name' do
      assert_raises(ActiveRecord::RecordNotFound) { Host.find_by_name!('nonexistent') }
    end

    should 'raise RecordNotFound for blank name' do
      assert_raises(ActiveRecord::RecordNotFound) { Host.find_by_name!(nil) }
    end
  end

  context 'case insensitive uniqueness' do
    should 'not allow duplicate names with different cases' do
      host1 = Host.create!(name: 'github.com', url: 'https://github.com', kind: 'git')
      host2 = Host.new(name: 'GitHub.com', url: 'https://github.com', kind: 'git')
      
      assert_not host2.valid?
      assert_includes host2.errors[:name], 'has already been taken'
    end
    
    should 'not allow uppercase variations' do
      host1 = Host.create!(name: 'gitlab.com', url: 'https://gitlab.com', kind: 'git')
      host2 = Host.new(name: 'GitLab.com', url: 'https://gitlab.com', kind: 'git')
      
      assert_not host2.valid?
      assert_includes host2.errors[:name], 'has already been taken'
    end
    
    should 'not allow mixed case variations' do
      host1 = Host.create!(name: 'codeberg.org', url: 'https://codeberg.org', kind: 'git')
      host2 = Host.new(name: 'Codeberg.org', url: 'https://codeberg.org', kind: 'git')
      
      assert_not host2.valid?
      assert_includes host2.errors[:name], 'has already been taken'
    end
  end

  context 'update_counts' do
    should 'set committers_count from associated committers' do
      host = create(:host, committers_count: 0)
      create_list(:committer, 3, host: host)

      host.update_counts

      assert_equal 3, host.reload.committers_count
    end
  end

  context 'update_owner_counts' do
    should 'upsert owner rows with visible repository counts' do
      host = create(:host)
      3.times { |i| create(:repository, :with_commits, host: host, full_name: "alpha/r#{i}") }
      create(:repository, :with_commits, host: host, full_name: "beta/r")
      create(:repository, host: host, full_name: "gamma/r", status: 'not_found')

      host.update_owner_counts

      assert_equal 3, host.owners.find_by(login: 'alpha').repositories_count
      assert_equal 1, host.owners.find_by(login: 'beta').repositories_count
      assert_nil host.owners.find_by(login: 'gamma')
    end

    should 'update repositories_count on existing owner and preserve hidden' do
      host = create(:host)
      existing = create(:owner, host: host, login: 'alpha', hidden: true, repositories_count: 0)
      create(:repository, :with_commits, host: host, full_name: "alpha/r")

      host.update_owner_counts

      existing.reload
      assert_equal 1, existing.repositories_count
      assert existing.hidden
    end

    should 'zero repositories_count for owners no longer in visible repos' do
      host = create(:host)
      stale = create(:owner, host: host, login: 'gone', repositories_count: 5, updated_at: 1.day.ago)
      create(:repository, :with_commits, host: host, full_name: "kept/r")

      host.update_owner_counts

      assert_equal 0, stale.reload.repositories_count
      assert_equal 1, host.owners.find_by(login: 'kept').repositories_count
    end
  end

  context 'sync_repository_async' do
    should 'skip hidden owners' do
      host = create(:host, :github)
      create(:owner, host: host, login: 'gone', hidden: true)

      assert_no_difference -> { host.repositories.count } do
        assert_nil host.sync_repository_async('gone/repo')
      end
    end
  end
end
