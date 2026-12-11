class ComplianceFileChecksController < ApplicationController
  skip_before_action :authenticate_user!, raise: false

  IN_PROGRESS_FU_STATUSES = %w[downloading validating].freeze

  def rules_snippet
    path = params[:path].to_s.strip
    result = Scfair::RulesSnippetExtractor.call(path, schema_id: params[:schema_id])
    if result[:error]
      render json: result, status: :not_found
    else
      render json: result
    end
  end

  def rules_yaml
    render json: Scfair::RulesYamlDocument.call(schema_id: params[:schema_id])
  end

  # GET /compliance/checks?source_url=... and/or ?filename=...[&fragments_url=...]
  # A lookup by source_url is public; a lookup by filename alone returns only the asker's own checks (signed-in user,
  # or guest browser session) and the admin catalog checks (StandaloneComplianceCheck.visible_by_filename_to).
  # GET /api/compliance/checks?source_url=...[&fragments_url=...][&recheck=1][&include=metadata]
  # API: URL-only lookup. Returns stored results when present; with recheck=1 or when
  # no results exist yet, queues download+validation and returns 202 until complete.
  # include=metadata adds the facet block (metadata_json); a completed check recorded
  # before facet metadata existed is re-validated (202) so the block can be filled.
  # fragments_url: the optional ATAC fragments file checked with the dataset. A stored or running check
  # matches only with the same fragments file URL, and a check without one only a request without one.
  def lookup
    if api_compliance_lookup?
      api_lookup
    else
      public_lookup
    end
  end

  def index
    @available_schemas = Scfair::CheckCatalog.available_schemas
    @default_schema_id = Scfair::Rules::DEFAULT_SCHEMA_ID
  end

  def create
    schema_id = params[:schema_id].presence || Scfair::Rules::DEFAULT_SCHEMA_ID
    source = params[:source].to_s
    raise ArgumentError, 'Browser uploads use chunked upload via /fus/upload_chunk' if source.blank? || source == 'upload'

    url = params[:data_url].to_s.strip
    raise ArgumentError, 'No URL provided' if url.blank?

    payload = enqueue_url_validation!(url: url, schema_id: schema_id, fragments_url: fragments_url_param)
    render json: payload
  rescue URI::InvalidURIError
    render json: { error: 'Invalid URL' }, status: :unprocessable_entity
  rescue OutboundDownloadRateLimit::Exceeded => e
    render_rate_limited(e)
  rescue ArgumentError => e
    render json: { error: e.message }, status: :unprocessable_entity
  rescue StandardError => e
    render json: { error: "Unable to queue validation: #{e.message}" }, status: :internal_server_error
  end

  def status
    task_id = params[:task_id].to_s
    payload = IsolatedComplianceStatusStore.read(task_id)
    if payload
      render json: payload
    else
      render json: { error: 'Task not found' }, status: :not_found
    end
  end

  private

  def api_compliance_lookup?
    request.path.start_with?('/api/')
  end

  def public_lookup
    source_url = params[:source_url].to_s.strip.presence
    filename = params[:filename].to_s.strip.presence
    if source_url.blank? && filename.blank?
      render json: { error: 'Provide source_url and/or filename' }, status: :unprocessable_entity
      return
    end

    scope = StandaloneComplianceCheck.latest_matching(
      source_url: source_url,
      filename: filename,
      fragments_url: fragments_url_param
    )
    if source_url.blank?
      scope = scope.merge(StandaloneComplianceCheck.visible_by_filename_to(user: current_user, sandbox_key: session[:sandbox],
                                                                           admin: admin?))
    end
    check = scope.first

    unless check
      render json: { error: 'No matching compliance check found' }, status: :not_found
      return
    end

    render_check_lookup_payload(check)
  end

  def api_lookup
    source_url = params[:source_url].to_s.strip.presence
    if source_url.blank?
      render json: { error: 'Provide source_url (API lookup is URL-only)' }, status: :unprocessable_entity
      return
    end

    fragments_url = fragments_url_param
    recheck = ActiveModel::Type::Boolean.new.cast(params[:recheck])
    unless recheck
      check = StandaloneComplianceCheck.latest_matching(source_url: source_url, fragments_url: fragments_url).first
      if check && !(include_metadata? && check.needs_metadata_refresh?)
        render_check_lookup_payload(check)
        return
      end

      in_progress = find_in_progress_compliance_fu(source_url, fragments_url)
      if in_progress
        render_api_validation_accepted(in_progress, fragments_url: fragments_url)
        return
      end
    end

    schema_id = params[:schema_id].presence || Scfair::Rules::DEFAULT_SCHEMA_ID
    payload = enqueue_url_validation!(url: source_url, schema_id: schema_id, fragments_url: fragments_url)
    render json: api_validation_accepted_payload(payload.merge(source_url: source_url)),
           status: :accepted
  rescue URI::InvalidURIError
    render json: { error: 'Invalid URL' }, status: :unprocessable_entity
  rescue OutboundDownloadRateLimit::Exceeded => e
    render_rate_limited(e)
  rescue ArgumentError => e
    render json: { error: e.message }, status: :unprocessable_entity
  rescue StandardError => e
    render json: { error: "Unable to queue validation: #{e.message}" }, status: :internal_server_error
  end

  def render_check_lookup_payload(check)
    payload = {
      id: check.id,
      task_id: check.task_id,
      filename: check.filename,
      source_url: check.source_url,
      fragments_filename: check.fragments_filename,
      fragments_url: check.fragments_url,
      schema_id: check.schema_id,
      format: check.format,
      passed: check.passed,
      status: check.status,
      checked_at: check.checked_at,
      admin_run: check.admin_run,
      metadata_available: check.metadata_json.present?,
      result: result_with_facet_metadata(check)
    }
    payload[:metadata] = check.metadata_json if include_metadata?

    if ActiveModel::Type::Boolean.new.cast(params[:download])
      send_data payload.to_json,
                filename: "scfair_compliance_check_#{check.id}.json",
                type: 'application/json; charset=utf-8',
                disposition: 'attachment'
    else
      render json: payload
    end
  end

  # The stored result_json leaves out the per-value cell counts (kept in metadata_json); put them
  # back as result.facet_metadata so the output JSON matches the project result JSON. The fragments
  # file input is given at the top level (fragments_url, fragments_filename).
  def result_with_facet_metadata(check)
    result = check.result_json
    return result unless result.is_a?(Hash)

    result = result.except(StandaloneComplianceCheck::FRAGMENTS_INPUT_KEY)
    return result if check.metadata_json.blank?

    result.merge('facet_metadata' => check.metadata_json)
  end

  # ?include=metadata (comma-separated list, e.g. include=metadata,foo).
  def include_metadata?
    params[:include].to_s.split(',').map { |v| v.strip.downcase }.include?('metadata')
  end

  # A running check of source_url with the same fragments file URL (none when fragments_url is blank).
  def find_in_progress_compliance_fu(source_url, fragments_url = nil)
    upload_type_id = UploadType.id_for('compliance_file_check')
    return nil if upload_type_id.blank?

    Fu.where(url: source_url, upload_type: upload_type_id)
      .where(status: IN_PROGRESS_FU_STATUSES)
      .where.not(compliance_task_id: [nil, ''])
      .order(id: :desc)
      .detect do |fu|
        ComplianceFragmentsInput.url_for_task(fu.compliance_task_id, exclude_fu_id: fu.id) == fragments_url.presence
      end
  end

  # Optional ATAC fragments file URL (create: fragments_url form field; lookup: query parameter).
  def fragments_url_param
    params[:fragments_url].to_s.strip.presence
  end

  def render_api_validation_accepted(fu, fragments_url: nil)
    task_id = fu.compliance_task_id
    status_payload = IsolatedComplianceStatusStore.read(task_id).presence || {
      status: fu.status,
      task_id: task_id,
      fu_id: fu.id
    }
    render json: api_validation_accepted_payload(
      status_payload.merge(
        task_id: task_id,
        status: status_payload[:status] || status_payload['status'] || fu.status,
        schema_id: fu.compliance_schema_id,
        fu_id: fu.id,
        source_url: fu.url,
        fragments_url: fragments_url
      )
    ), status: :accepted
  end

  def api_validation_accepted_payload(payload)
    task_id = payload[:task_id] || payload['task_id']
    {
      task_id: task_id,
      status: payload[:status] || payload['status'],
      schema_id: payload[:schema_id] || payload['schema_id'],
      fu_id: payload[:fu_id] || payload['fu_id'],
      source_url: payload[:source_url] || payload['source_url'],
      fragments_url: payload[:fragments_url] || payload['fragments_url'],
      status_url: "/compliance/file-check/#{task_id}/status",
      message: 'Validation in progress; poll status_url or this endpoint until results are available'
    }.compact
  end

  # fragments_url: the optional ATAC fragments file, downloaded after the dataset by the same job, with the same
  # URL guard, size limit and cleanup; it counts as a second download for the rate limit.
  def enqueue_url_validation!(url:, schema_id:, fragments_url: nil)
    schema_id = ComplianceFileCheckQueueService.validate_schema_id!(schema_id)
    uri = URI.parse(url)
    raise ArgumentError, 'Only HTTP/HTTPS URLs are supported' unless uri.is_a?(URI::HTTP)

    fragments_uri = parse_fragments_url!(fragments_url) if fragments_url.present?
    check_outbound_url!(url)
    check_outbound_url!(fragments_uri.to_s, label: 'Fragments file URL') if fragments_uri
    upload_type_id = UploadType.id_for('compliance_file_check')
    raise ArgumentError, 'compliance_file_check upload type is missing' if upload_type_id.blank?

    enforce_download_limits!(upload_type_id, downloads: fragments_uri ? 2 : 1)
    task_id = SecureRandom.uuid
    original_filename = File.basename(uri.path).presence || 'remote_file'

    fu = Fu.transaction do
      dataset_fu = Fu.create!(
        upload_file_name: 'pending.download',
        upload_file_size: 0,
        name: original_filename,
        status: 'downloading',
        upload_type: upload_type_id,
        user_id: current_user&.id,
        project_key: current_user ? nil : session[:sandbox],
        url: uri.to_s,
        compliance_schema_id: schema_id,
        compliance_task_id: task_id,
        admin_run: admin?,
        creator_ip: request_creator_ip
      )
      ComplianceFragmentsInput.create_for_url!(task_id: task_id, url: fragments_uri.to_s, dataset_fu: dataset_fu) if fragments_uri
      dataset_fu
    end

    initial = {
      status: 'downloading',
      task_id: task_id,
      progress: 0,
      transfer_progress: 0,
      message: 'Downloading file...',
      fu_id: fu.id
    }
    IsolatedComplianceStatusStore.write(task_id, initial)
    IsolatedComplianceUrlDownloadJob.perform_later(fu.id)

    {
      task_id: task_id,
      status: 'downloading',
      schema_id: schema_id,
      fu_id: fu.id,
      fragments_url: fragments_uri&.to_s
    }.compact
  end

  def parse_fragments_url!(fragments_url)
    uri = URI.parse(fragments_url.to_s.strip)
    raise ArgumentError, 'Fragments file URL: only HTTP/HTTPS URLs are supported' unless uri.is_a?(URI::HTTP)

    uri
  rescue URI::InvalidURIError
    raise ArgumentError, 'Invalid fragments file URL'
  end

  # Refuses URLs the server must not fetch (SSRF). The download job checks again, on every redirect.
  def check_outbound_url!(url, label: nil)
    return if LocalAsapGetFileCopyService.local_get_file_url?(url)

    OutboundUrlGuard.check!(url)
  rescue OutboundUrlGuard::Blocked => e
    raise ArgumentError, [label, e.message].compact.join(': ')
  end

  # Guests are counted per client address, signed-in users per account; admins are not limited.
  # downloads: URLs this check fetches (2 with a fragments file).
  def enforce_download_limits!(upload_type_id, downloads: 1)
    return if admin?

    scope = Fu.where(upload_type: upload_type_id)
    if current_user
      key = "user:#{current_user.id}"
      scope = scope.where(user_id: current_user.id)
    else
      ip = request_creator_ip.presence
      key = ip ? "ip:#{ip}" : "session:#{session[:sandbox]}"
      scope = ip ? scope.where(user_id: nil, creator_ip: ip) : scope.where(user_id: nil, project_key: session[:sandbox])
    end
    OutboundDownloadRateLimit.check_inflight!(scope)
    downloads.times { OutboundDownloadRateLimit.hit!(key) }
  end

  def render_rate_limited(error)
    response.set_header('Retry-After', error.retry_after.to_s)
    render json: { error: error.message }, status: :too_many_requests
  end
end
