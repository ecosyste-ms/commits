class Api::V1::RepositoriesController < Api::V1::ApplicationController
  before_action :find_host, only: [:index, :show, :ping]
  skip_before_action :set_cache_headers, only: [:lookup, :ping]
  skip_before_action :set_api_cache_headers, only: [:lookup, :ping]

  def index
    scope = @host.repositories.visible.owner_visible.includes(:host)
    scope = scope.created_after(params[:created_after]) if params[:created_after].present?
    scope = scope.updated_after(params[:updated_after]) if params[:updated_after].present?

    sort = sanitize_sort(Repository.sortable_columns, default: 'last_synced_at')
    if params[:order] == 'asc'
      scope = scope.order(sort.asc)
    else
      scope = scope.order(sort.desc)
    end

    @pagy, @repositories = pagy_countless(scope)
    fresh_when @repositories, public: true
  end

  def lookup
    url = params[:url]

    host = nil
    path = nil

    if url.present? && url.start_with?('git@')
      # Handle SSH format like git@github.com:user/repo.git
      parts = url.split(':', 2)
      raise ActiveRecord::RecordNotFound unless parts.length == 2 && parts[1].present?

      user_host, repo_path = parts
      host = user_host.split('@').last
      path = repo_path.delete_suffix('.git').chomp('/')
    else
      begin
        parsed_url = Addressable::URI.parse(url)
        host = parsed_url.host
        path = parsed_url.path.delete_prefix('/').delete_suffix('.git').chomp('/')
      rescue
        raise ActiveRecord::RecordNotFound
      end
    end

    raise ActiveRecord::RecordNotFound unless host.present? && path.present?

    @host = Host.find_by_domain(host)
    raise ActiveRecord::RecordNotFound unless @host

    return if reject_disabled_crawl(path)
    @repository ||= @host.repositories.find_by('lower(full_name) = ?', path.downcase)

    if @repository
      raise ActiveRecord::RecordNotFound if @repository.owner_hidden?
      if @repository.last_synced_at.blank? || @repository.last_synced_at < 1.day.ago
        @repository.sync_async(request.remote_ip)
      end
      return render_pending_repository(@repository) if @repository.sync_pending?

      fresh_when @repository, public: true
      redirect_to api_v1_host_repository_path(@host, @repository)
    else
      @repository = @host.sync_repository_async(path, request.remote_ip)
      raise ActiveRecord::RecordNotFound unless @repository

      render_pending_repository(@repository)
    end
  end

  def show
    return if reject_disabled_crawl(params[:id])
    @repository ||= @host.repositories.find_by!('lower(full_name) = ?', params[:id].downcase)
    raise ActiveRecord::RecordNotFound if @repository.owner_hidden?
    return render_pending_repository(@repository) if @repository.sync_pending?

    fresh_when @repository, public: true

    # Load hidden committers for this repository in one query
    hidden_committer_list = @repository.committer_list.where(hidden: true)
    hidden_logins = Set.new(hidden_committer_list.map(&:login).compact)
    hidden_emails = Set.new(hidden_committer_list.flat_map(&:emails))

    # Filter committers
    @committers = (@repository.committers || []).reject do |c|
      hidden_logins.include?(c['login']) || hidden_emails.include?(c['email'])
    end

    @past_year_committers = (@repository.past_year_committers || []).reject do |c|
      hidden_logins.include?(c['login']) || hidden_emails.include?(c['email'])
    end
  end

  def ping
    return if reject_disabled_crawl(params[:id], ping: true)
    raise ActiveRecord::RecordNotFound if @host.owner_hidden?(params[:id].split('/').first)

    @repository = Repository.find_or_create_from_host(@host, params[:id])
    raise ActiveRecord::RecordNotFound if @repository.nil?

    # Skip if recently synced
    if @repository.last_synced_at.blank? || @repository.last_synced_at < 1.day.ago
      @repository.sync_async(request.remote_ip)
    end

    render json: { message: 'pong' }
  end

end
