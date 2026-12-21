# frozen_string_literal: true

# Orchestrates async project publication:
# start (request: checks, being_published, enqueue StartProjectPublicationJob)
#   -> prepare (job: input SHA256, ensure H5AD exports)
#   -> continue (job, again after each export_h5ad run: validate H5ADs) -> finalize (public).
# Hashing, export preparation and scFAIR validation can take minutes, so none of it runs in
# the web request.
class ProjectPublicationService
  class Error < StandardError; end

  # Progress bar ranges (percent) per step; see Project::PUBLICATION_STEPS.
  CHECKSUM_PROGRESS = 5
  EXPORT_START_PROGRESS = 10
  EXPORT_END_PROGRESS = 60
  VALIDATION_END_PROGRESS = 95
  PUBLISH_PROGRESS = 98
  # Validator progress callbacks fire often; persist/broadcast at most this often per step.
  PROGRESS_MIN_INTERVAL_SEC = 1.0

  def self.start!(project, user_id:, logger: Rails.logger)
    new(project, user_id: user_id, logger: logger).start!
  end

  def self.prepare!(project, user_id: nil, logger: Rails.logger)
    new(project, user_id: user_id || project.user_id, logger: logger).prepare!
  end

  def self.continue!(project, logger: Rails.logger)
    new(project, user_id: project.user_id, logger: logger).continue!
  end

  def self.cancel!(project, logger: Rails.logger)
    new(project, user_id: project.user_id, logger: logger).cancel!
  end

  def initialize(project, user_id:, logger: Rails.logger)
    @project = project
    @user_id = user_id
    @logger = logger
  end

  def start!
    raise Error, 'Project is already public' if @project.public?
    raise Error, 'Publication is already in progress' if @project.publishing?
    raise Error, 'Sandbox projects cannot be published' if @project.sandbox?

    can_publish, reason = @project.can_be_public?
    raise Error, reason if !can_publish

    @project.start_publishing!
    @logger.info("[ProjectPublicationService] start project=#{@project.key}")
    StartProjectPublicationJob.perform_later(@project.id, @user_id)
    { status: 'started' }
  end

  # Runs in StartProjectPublicationJob (and on worker recovery): safe to repeat, since
  # ensure_h5ad_exports_for_project reuses ready or in-flight export runs.
  def prepare!
    @project.reload
    return { status: 'noop' } unless @project.publishing?
    return { status: 'noop' } if @project.public?

    if @project.input_content_sha256.blank?
      report_progress(step: 'checksum', progress: CHECKSUM_PROGRESS, message: 'Computing the input file checksum')
      sha = InputFileSha256.ensure_for_project!(@project)
      @project.update!(input_content_sha256: sha) if sha.present?
    end

    report_progress(
      step: 'export',
      progress: EXPORT_START_PROGRESS,
      message: 'Preparing metadata and submitting H5AD exports'
    )
    policy_error = gene_policy_error
    return abort!(policy_error) if policy_error

    results = Basic.ensure_h5ad_exports_for_project(@logger, @project, @user_id)
    if results.empty?
      return abort!('No matrix loom files found to export for publication')
    end

    # Exports that could not even be started carry their reason; surface it, as the user
    # only sees publication_error now that this runs in a job.
    not_started = results.select { |r| r[:error].present? && !%w[ready pending running].include?(r[:h5ad_status]) }
    if not_started.any?
      detail = not_started.map { |r| "#{r[:loom_rel]}: #{r[:error]}" }.join('; ')
      return abort!("H5AD export could not be started for publication (#{detail})")
    end

    continue!
  end

  # Re-evaluate export status / H5AD validation for a project that is being_published.
  def continue!
    @project.reload
    return { status: 'noop' } unless @project.publishing?
    return { status: 'noop' } if @project.public?

    loom_rels = Basic.project_matrix_loom_rels(@project)
    if loom_rels.empty?
      @project.abort_publishing!(reason: 'No matrix loom files found to export for publication')
      return { status: 'aborted', error: @project.publication_error }
    end

    statuses = loom_rels.map do |loom_rel|
      run = Basic.latest_h5ad_export_run(@project, loom_rel)
      # Stale when written with another gene choice than the project's (prepare! requires a compliant one).
      status = Basic.h5ad_export_status(@project, loom_rel, run: run)
      { loom_rel: loom_rel, run: run, h5ad_status: status }
    end

    if statuses.any? { |s| %w[pending running].include?(s[:h5ad_status]) }
      report_export_progress(statuses)
      @logger.info(
        "[ProjectPublicationService] waiting for exports project=#{@project.key} " \
        "statuses=#{statuses.map { |s| "#{s[:loom_rel]}=#{s[:h5ad_status]}" }.join(',')}"
      )
      return { status: 'waiting', looms: statuses }
    end

    failed = statuses.select { |s| %w[failed missing stale].include?(s[:h5ad_status]) }
    if failed.any?
      detail = failed.map { |s| "#{Basic.h5ad_rel_path_for_loom(s[:loom_rel])}:#{s[:h5ad_status]}" }.join(', ')
      reason = "H5AD export incomplete for publication (#{detail})"
      @project.abort_publishing!(reason: reason)
      @logger.warn("[ProjectPublicationService] abort project=#{@project.key} #{reason}")
      return { status: 'aborted', error: reason }
    end

    validation_error = validate_all_h5ads!(loom_rels)
    if validation_error
      @project.abort_publishing!(reason: validation_error)
      @logger.warn("[ProjectPublicationService] abort project=#{@project.key} #{validation_error}")
      return { status: 'aborted', error: validation_error }
    end

    report_progress(step: 'publish', progress: PUBLISH_PROGRESS, message: 'Making the project public')
    @project.finalize_publication!
    ExternalCatalogCandidate.sync_catalog_links_for_public_project!(@project)
    @logger.info(
      "[ProjectPublicationService] finalized project=#{@project.key} public_id=#{@project.public_id}"
    )
    { status: 'finalized', public_id: @project.public_id }
  end

  def cancel!
    raise Error, 'Project is not being published' unless @project.publishing?

    @project.cancel_publishing!
    @logger.info("[ProjectPublicationService] cancelled project=#{@project.key}")
    { status: 'cancelled' }
  end

  private

  # A public H5AD must be scFAIR-compliant: when a loom has genes sharing an Ensembl ID or not found in Ensembl,
  # the project must have chosen a policy that keeps one row per ID (not KEEP_ALL). Returns the reason, or nil.
  def gene_policy_error
    return nil if Scfair::GenePolicy.reduces?(CompliancePipeline.project_gene_policy(@project))
    return nil unless Basic.project_gene_choice_needed?(@project)

    'Choose how to handle genes sharing an Ensembl ID or not found in Ensembl (one row per Ensembl ID) before ' \
      'making the project public: keeping every row is not scFAIR-compliant.'
  end

  def abort!(reason)
    @project.abort_publishing!(reason: reason)
    @logger.warn("[ProjectPublicationService] abort project=#{@project.key} #{reason}")
    { status: 'aborted', error: reason }
  end

  def report_progress(step:, progress:, message:, current: nil, total: nil, throttle: false)
    if throttle && @last_progress_step == step
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - @last_progress_at.to_f
      return if elapsed < PROGRESS_MIN_INTERVAL_SEC
    end

    @last_progress_step = step
    @last_progress_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    @project.report_publication_progress!(
      step: step, progress: progress, message: message, current: current, total: total
    )
  rescue StandardError => e
    # Progress display must never break the publication itself.
    @logger.warn("[ProjectPublicationService] progress update failed project=#{@project.key}: #{e.class}: #{e.message}")
  end

  # SLURM exports report no inner progress: advance by the share of exports already ready.
  def report_export_progress(statuses)
    total = statuses.size
    ready = statuses.count { |s| s[:h5ad_status] == 'ready' }
    span = EXPORT_END_PROGRESS - EXPORT_START_PROGRESS
    report_progress(
      step: 'export',
      progress: EXPORT_START_PROGRESS + (span * ready / total.to_f),
      message: total == 1 ? 'Exporting the H5AD file' : "Exporting H5AD files (#{ready} of #{total} ready)",
      current: ready,
      total: total
    )
  end

  # Each file gets an equal slice of the validation range, filled by the validator's own
  # progress callbacks (0-100 per file).
  def validation_progress_callback(index, total)
    span = (VALIDATION_END_PROGRESS - EXPORT_END_PROGRESS) / total.to_f
    base = EXPORT_END_PROGRESS + (span * index)
    file_label = total == 1 ? 'Validating the H5AD file against scFAIR' : "Validating H5AD file #{index + 1} of #{total} against scFAIR"
    # ComplianceValidationCore calls progress callbacks with keyword arguments.
    lambda do |evt = {}, **kwargs|
      evt = evt.to_h.symbolize_keys.merge(kwargs)
      fraction = evt[:progress].to_f.clamp(0, 100) / 100.0
      detail = evt[:message].to_s.presence
      report_progress(
        step: 'validation',
        progress: base + (span * fraction),
        message: detail ? "#{file_label}: #{detail}" : file_label,
        current: index + 1,
        total: total,
        throttle: true
      )
    end
  end

  # Validates the H5AD export of each loom against scFAIR.
  def validate_all_h5ads!(loom_rels)
    project_dir = Basic.project_user_dir(@project)
    total = loom_rels.size
    loom_rels.each_with_index do |loom_rel, index|
      h5ad_rel = Basic.h5ad_rel_path_for_loom(loom_rel)
      h5ad_abs = project_dir + h5ad_rel
      unless h5ad_abs.exist? && h5ad_abs.size.positive?
        return "H5AD not found for validation: #{h5ad_rel}"
      end

      @logger.info(
        "[ProjectPublicationService] scFAIR h5ad validation project=#{@project.key} path=#{h5ad_abs}"
      )
      progress_cb = validation_progress_callback(index, total)
      progress_cb.call(progress: 0, message: nil)
      result = CompliancePipeline.validate_project_h5ad(h5ad_abs.to_s, @project, logger: @logger, &progress_cb)
      next if result.valid?

      sample = Array(result.errors).first(5).map { |e| format_validation_issue(e) }.join('; ')
      return (
        "scFAIR H5AD validation failed for #{h5ad_rel} " \
        "(#{Array(result.errors).size} error(s)): #{sample}"
      )
    end
    nil
  end

  def format_validation_issue(issue)
    case issue
    when Hash
      field = issue[:field] || issue['field']
      message = issue[:message] || issue['message'] || issue.inspect
      field.present? ? "#{field}: #{message}" : message.to_s
    else
      issue.to_s
    end
  end
end
