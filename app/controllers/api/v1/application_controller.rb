class Api::V1::ApplicationController < ApplicationController
  before_action :set_api_cache_headers
  after_action { pagy_headers_merge(@pagy) if @pagy }

  def set_api_cache_headers
    set_cache_headers(cdn_ttl: 1.hour)
  end

  def reject_disabled_crawl(full_name, ping: false)
    return false unless @host.can_crawl_api == false

    parts = full_name.split('/', -1)
    raise ActiveRecord::RecordNotFound if parts.any?(&:blank?)

    unless ping
      @repository = @host.repositories.find_by('lower(full_name) = ?', full_name.downcase)
      return false if @repository && !@repository.sync_pending?
    end

    raise ActiveRecord::RecordNotFound unless Repository::VALID_FULL_NAME.match?(full_name)
    raise ActiveRecord::RecordNotFound if @host.owner_hidden?(parts.first)

    response.cache_control.replace(no_store: true)
    render json: { error: 'Crawling disabled for this host' }, status: :forbidden
    true
  end

  def render_pending_repository(repository)
    response.cache_control.replace(no_store: true)
    response.headers['Retry-After'] = '60'

    render json: {
      status: 'pending',
      repository_url: api_v1_host_repository_url(repository.host, repository),
      commits_url: api_v1_host_repository_commits_url(repository.host, repository)
    }, status: :accepted
  end
end
