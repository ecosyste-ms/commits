json.array! @commits do |commit|
  json.partial! 'api/v1/commits/commit', commit: commit
  json.repository do
    json.extract! commit.repository, :id, :full_name, :fork
    json.html_url commit.repository.html_url
    json.repository_url api_v1_host_repository_url(commit.repository.host, commit.repository)
  end
end
