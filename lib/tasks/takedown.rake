namespace :takedown do
  desc "Hide a user and remove their repositories. LOGIN=username [HOST=GitHub]"
  task hide_user: :environment do
    login = ENV['LOGIN']
    host_name = ENV['HOST'] || 'GitHub'
    abort "LOGIN is required" if login.blank?

    host = Host.find_by_name(host_name)
    abort "Host #{host_name} not found" if host.nil?

    owner = host.owners.find_by('lower(login) = ?', login.downcase)
    owner ||= host.owners.create!(login: login)
    owner.update!(hidden: true)
    puts "[commits] hidden owner #{host.name}/#{owner.login}"

    committers = host.committers.where('lower(login) = ?', login.downcase)
    committers.each do |c|
      c.update!(hidden: true)
      puts "[commits] hidden committer #{host.name}/#{c.login}"
      c.scrub_stored_identity do |repo, redacted|
        puts "[commits] scrubbed #{repo.full_name} (#{redacted} commit rows)"
      end
    end

    repos = host.repositories.where('lower(owner) = ?', login.downcase)
    count = repos.count
    repos.find_each do |repo|
      puts "[commits] destroying #{repo.full_name}"
      repo.destroy
    end
    puts "[commits] destroyed #{count} repositories for #{host.name}/#{login}"
  end

  desc "Hide a committer by email and scrub existing data. EMAIL=addr [HOST=GitHub]"
  task hide_committer: :environment do
    email = ENV['EMAIL']
    host_name = ENV['HOST'] || 'GitHub'
    abort "EMAIL is required" if email.blank?

    host = Host.find_by_name(host_name)
    abort "Host #{host_name} not found" if host.nil?

    # Nothing keeps an address on one profile, so every profile holding it is hidden.
    committers = host.committers.email_ignoring_case(email).to_a
    committers = [host.committers.create!(emails: [email])] if committers.empty?

    repo_count = 0
    committers.each do |committer|
      committer.update!(hidden: true)
      puts "[commits] hidden committer #{host.name}/#{committer}"
      committer.scrub_stored_identity do |repo, redacted|
        puts "[commits] scrubbed #{repo.full_name} (#{redacted} commit rows)"
        repo_count += 1
      end
    end
    puts "[commits] scrubbed #{repo_count} repositories for #{host.name}/#{email}"
  end

  desc "Scrub every hidden committer from all stored commits; reads the whole commits table. [HOST=GitHub]"
  task scrub_commits: :environment do
    host_name = ENV['HOST'] || 'GitHub'
    host = Host.find_by_name(host_name)
    abort "Host #{host_name} not found" if host.nil?

    total = host.scrub_hidden_commits do |done_id, last_id, redacted|
      puts "[commits] read to commit id #{done_id} of #{last_id} (#{redacted} commit rows scrubbed)"
    end
    puts "[commits] scrubbed #{total} commit rows for #{host.name}"
  end

  desc "Report what exists for a user. LOGIN=username [HOST=GitHub]"
  task report: :environment do
    login = ENV['LOGIN']
    host_name = ENV['HOST'] || 'GitHub'
    abort "LOGIN is required" if login.blank?

    host = Host.find_by_name(host_name)
    abort "Host #{host_name} not found" if host.nil?

    owner = host.owners.find_by('lower(login) = ?', login.downcase)
    committer = host.committers.find_by('lower(login) = ?', login.downcase)
    repo_count = host.repositories.where('lower(owner) = ?', login.downcase).count
    puts "[commits] #{host.name}/#{login}: owner=#{owner ? (owner.hidden? ? 'hidden' : 'visible') : 'none'} committer=#{committer ? (committer.hidden? ? 'hidden' : 'visible') : 'none'} repositories=#{repo_count}"
  end
end
