class Api::V1::CommitsController < Api::V1::ApplicationController
  FULL_SHA = /\A(\h{40}|\h{64})\z/

  before_action :find_host, only: [:index]

  def index
    repository_parts = params[:repository_id].split('/', -1)
    raise ActiveRecord::RecordNotFound unless Repository::VALID_FULL_NAME.match?(params[:repository_id])
    raise ActiveRecord::RecordNotFound if repository_parts.any?(&:blank?)

    return if reject_disabled_crawl(params[:repository_id])

    owner = repository_parts.first
    raise ActiveRecord::RecordNotFound if @host.owner_hidden?(owner)

    @repository ||= Repository.find_or_create_from_host(@host, params[:repository_id])
    raise ActiveRecord::RecordNotFound unless @repository

    if @repository.sync_pending?
      @repository.sync_async(request.remote_ip)
      return render_pending_repository(@repository)
    end

    scope = @repository.commits

    scope = scope.since(params[:since]) if params[:since].present?
    scope = scope.until(params[:until]) if params[:until].present?

    sort = sanitize_sort(Commit.sortable_columns, default: 'timestamp')
    if params[:order] == 'asc'
      scope = scope.order(sort.asc)
    else
      scope = scope.order(sort.desc)
    end

    @pagy, @commits = pagy_countless(scope)
    fresh_when @commits, public: true
  end

  def search
    sha = params[:sha].to_s.strip.downcase
    unless sha.match?(FULL_SHA)
      return render json: { error: 'sha must be a full 40 or 64 character commit SHA' }, status: :bad_request
    end

    scope = Commit.where(sha: sha)
                  .joins(:repository)
                  .merge(Repository.owner_visible)
                  .includes(repository: :host)
                  .order(:id)

    @pagy, @commits = pagy_countless(scope)
    fresh_when etag: [@commits, @commits.map(&:repository)], public: true
  end
end
