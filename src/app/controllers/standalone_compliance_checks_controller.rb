# frozen_string_literal: true

class StandaloneComplianceChecksController < ApplicationController
  include ComplianceHelpers

  PER_PAGE = 25

  # Placeholder shown in a shared view wherever the dataset or fragments file URL appeared (they may be signed links).
  HIDDEN_URL_LABEL = '[URL hidden]'

  before_action :set_standalone_compliance_check, only: %i[show share unshare]
  before_action :authenticate_user!, only: :index
  before_action :authorize_admin, only: :index
  before_action :authorize_standalone_compliance_check_show!, only: :show
  before_action :authorize_standalone_compliance_check_share!, only: %i[share unshare]

  def index
    @origin_filter = StandaloneComplianceCheck.origin_filter(params[:origin])
    @portal_source = StandaloneComplianceCheck.portal_source_filter(params[:source])
    @page = [params[:page].to_i, 1].max
    @per_page = PER_PAGE

    scope = StandaloneComplianceCheck
            .for_origin_filter(@origin_filter)
            .for_portal_source(@portal_source)
            .includes(:user)
            .recent
    @total_count = scope.count
    total_pages = [(@total_count.to_f / @per_page).ceil, 1].max
    @page = [@page, total_pages].min
    @standalone_compliance_checks = scope.offset((@page - 1) * @per_page).limit(@per_page)
    @passed_count = scope.passed.count
    @failed_status_count = scope.where(status: 'failed').count
    @all_count = StandaloneComplianceCheck.count
    @admin_count = StandaloneComplianceCheck.admin_runs.count
    @user_count = StandaloneComplianceCheck.user_runs.count
  end

  def show
    @can_share = can_share_check?(@standalone_compliance_check)
    load_validation_result
  end

  # GET /compliance/shared/:token: the read-only view of a check whose owner created a share link. Open to anyone
  # with the link; the dataset and fragments file URLs and the submitter are not shown.
  def shared
    @standalone_compliance_check = StandaloneComplianceCheck.find_shared!(params[:token])
    @shared_view = true
    load_validation_result
    response.set_header('X-Robots-Tag', 'noindex, nofollow')
    response.set_header('Referrer-Policy', 'no-referrer')
    render :show
  rescue ActiveRecord::RecordNotFound
    render plain: 'This shared link does not exist or was revoked.', status: :not_found
  end

  # POST /standalone_compliance_checks/:id/share: creates (or returns) the share link.
  def share
    token = @standalone_compliance_check.ensure_share_token!
    render json: { shared: true, share_url: shared_standalone_compliance_check_url(token: token) }
  end

  # DELETE /standalone_compliance_checks/:id/share: revokes the share link; the old link then returns 404.
  def unshare
    @standalone_compliance_check.revoke_share_token!
    render json: { shared: false }
  end

  private

  def load_validation_result
    check = @standalone_compliance_check
    @validation_result = validation_result_from_check(check)
    @failure_message = failure_message(check) if check.status == 'failed'
    if @shared_view
      @validation_result = hide_dataset_urls(@validation_result, check) if @validation_result
      @failure_message = hide_dataset_urls(@failure_message, check) if @failure_message
    end
    @compliance_check_groups = resolve_compliance_check_groups(@validation_result) if @validation_result.present?
  end

  def failure_message(check)
    error = check.result_json.is_a?(Hash) ? check.result_json['error'].presence : nil
    error || 'Validation job failed without details.'
  end

  def can_share_check?(check)
    return false if check.admin_run? # catalog checks are public already

    admin? || check.owned_by?(user: current_user, sandbox_key: session[:sandbox])
  end

  def set_standalone_compliance_check
    @standalone_compliance_check = StandaloneComplianceCheck.find(params[:id])
  end

  # Admin automatic catalog checks are public; a user-submitted check is shown to its owner (user, or the guest's
  # browser session) and admins, and to anyone through its share link (#shared).
  def authorize_standalone_compliance_check_show!
    return if @standalone_compliance_check.admin_run?
    return if @standalone_compliance_check.owned_by?(user: current_user, sandbox_key: session[:sandbox])

    authenticate_user!
    return if performed?

    authorize_admin
  end

  def authorize_standalone_compliance_check_share!
    return if can_share_check?(@standalone_compliance_check)

    render json: { error: 'Not allowed to share this check' }, status: :forbidden
  end

  # Replaces every copy of the check's dataset and fragments file URLs in value (a result hash or a message), and
  # drops the result's fragments file input.
  def hide_dataset_urls(value, check)
    urls = [check.source_url, check.fragments_url].map { |u| u.to_s.strip.presence }.compact.uniq
    case value
    when Hash
      value.except(StandaloneComplianceCheck::FRAGMENTS_INPUT_KEY)
           .each_with_object(value.class.new) { |(k, v), h| h[k] = hide_dataset_urls(v, check) }
    when Array then value.map { |v| hide_dataset_urls(v, check) }
    when String then urls.reduce(value) { |str, url| str.gsub(url, HIDDEN_URL_LABEL) }
    else value
    end
  end

  def validation_result_from_check(check)
    return nil if check.status == 'failed'
    return nil if check.result_json.blank?

    check.result_json.with_indifferent_access
  end
end
