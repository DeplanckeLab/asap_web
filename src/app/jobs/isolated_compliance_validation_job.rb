# frozen_string_literal: true

class IsolatedComplianceValidationJob < ApplicationJob
  queue_as :default

  # fragments_fu_id: the optional ATAC fragments file given with the dataset (ComplianceFragmentsInput); without it,
  # the fragments Fu carrying task_id (a URL check).
  def perform(task_id, file_path, schema_id, original_filename, fu_id: nil, fragments_fu_id: nil)
    meta = metadata_from_fu(fu_id, original_filename)
    fragments = nil
    recorded = false
    fragments_fu = ComplianceFragmentsInput.for_check(task_id, fragments_fu_id: fragments_fu_id, exclude_fu_id: fu_id)
    fragments = ComplianceFragmentsInput.describe(fragments_fu)

    started_payload = {
      status: 'started',
      task_id: task_id,
      message: 'Validation started',
      progress: 1,
      filename: meta[:filename]
    }
    write_status(task_id, started_payload)
    broadcast(task_id, started_payload)
    file_path = typed_upload_path(fu_id, file_path)

    service = ScfairComplianceService.new(file_path: file_path, schema_id: schema_id, logger: Rails.logger,
                                          fragments_path: fragments_fu&.file_path&.to_s) do |evt|
      payload = {
        status: 'progress',
        task_id: task_id,
        progress: evt[:progress],
        stage: evt[:stage],
        format: evt[:format],
        message: evt[:message],
        current: evt[:current],
        total: evt[:total]
      }.compact
      write_status(task_id, payload)
      broadcast(task_id, payload)
    end

    result = service.validate
    check = StandaloneComplianceCheckRecorder.record_completed!(
      task_id: task_id,
      result: result,
      filename: meta[:filename],
      schema_id: schema_id,
      user_id: meta[:user_id],
      source_url: meta[:source_url],
      fu_id: fu_id,
      admin_run: meta[:admin_run],
      creator_ip: meta[:creator_ip],
      fragments: fragments
    )
    recorded = true

    completed_payload = {
      status: 'completed',
      task_id: task_id,
      progress: 100,
      message: result[:valid] ? 'Validation completed successfully' : 'Validation completed with issues',
      result: result,
      fu_id: fu_id,
      fragments: fragments,
      # The stored check, for the page's share link (POST /standalone_compliance_checks/:id/share).
      check_id: check.id
    }.compact
    write_status(task_id, completed_payload)
    broadcast(task_id, completed_payload)
    mark_fu_validated(fu_id)
  rescue StandardError => e
    error_message = Scfair::EchoCap.message(e.message.to_s)
    failed_payload = {
      status: 'failed',
      task_id: task_id,
      message: "Validation failed: #{error_message}",
      error: error_message
    }
    write_status(task_id, failed_payload)
    broadcast(task_id, failed_payload)
    mark_fu_failed(fu_id, error_message)
    record_failure_safely(task_id, error_message, schema_id, original_filename, fu_id, fragments) unless recorded
    Rails.logger.error("[IsolatedComplianceValidationJob] #{e.class}: #{e.message}")
    Rails.logger.error(e.backtrace.join("\n")) if e.backtrace
  ensure
    # After validation the StandaloneComplianceCheck already stores the result.
    # Remote downloads only existed to feed this job: delete their Fu + files via
    # fu_id. Browser uploads (no URL) are kept for project creation.
    if fu_id.blank?
      cleanup_file(file_path)
    else
      cleanup_remote_download_fu!(fu_id, file_path)
    end
    # A downloaded fragments file goes with its dataset; an uploaded one is kept, as the uploaded dataset is.
    ComplianceFragmentsInput.cleanup_remote!(task_id)
  end

  private

  def metadata_from_fu(fu_id, original_filename)
    filename = original_filename.to_s.presence
    return { filename: filename, user_id: nil, source_url: nil, admin_run: false, creator_ip: nil } if fu_id.blank?

    fu = Fu.find(fu_id)
    {
      filename: fu.name.presence || fu.upload_file_name.presence || filename,
      user_id: fu.user_id,
      source_url: fu.url.presence,
      admin_run: ActiveModel::Type::Boolean.new.cast(fu.admin_run),
      creator_ip: fu.creator_ip.to_s.strip.presence
    }
  end

  # A browser upload is stored under the extension of its name (input_file.h5ad), which decides how the extractor
  # reads it. Its content decides, as for a URL download (IsolatedComplianceUrlDownloadJob): a Loom, H5AD, H5MU or
  # AnnData-Zarr file under another format's extension is renamed to its own (input_file.loom...) before the check.
  # A file not recognised (not HDF5 or zip, or another layout) keeps its name; the extractor reports what it cannot
  # read.
  def typed_upload_path(fu_id, file_path)
    fu = fu_id.present? ? Fu.find_by(id: fu_id) : nil
    return file_path unless fu && fu.url.to_s.strip.blank? && fu.file_path.present?
    return file_path unless File.expand_path(file_path.to_s) == File.expand_path(fu.file_path.to_s) && File.file?(file_path.to_s)

    detected = ComplianceFileCheckQueueService.detect_compliance_format(file_path.to_s)
    return file_path if detected.nil?

    extension = ComplianceFileCheckQueueService.extension_for_format(detected)
    return file_path if File.basename(file_path.to_s).downcase.end_with?(extension)

    typed_name = "input_file#{extension}"
    typed_path = File.join(File.dirname(file_path.to_s), typed_name)
    File.rename(file_path.to_s, typed_path)
    fu.update!(upload_file_name: typed_name)
    Rails.logger.info("[IsolatedComplianceValidationJob] Fu##{fu.id} holds a #{detected} file: renamed #{typed_name}")
    typed_path
  end

  def cleanup_remote_download_fu!(fu_id, file_path)
    fu = Fu.find_by(id: fu_id)
    return unless fu
    return if fu.url.to_s.strip.blank?

    cleanup_file(file_path)
    cleanup_fu_upload_dir!(fu)
    fu.destroy!
  rescue StandardError => e
    Rails.logger.warn(
      "[IsolatedComplianceValidationJob] Could not cleanup remote download Fu##{fu_id}: " \
      "#{e.class}: #{e.message}"
    )
  end

  def cleanup_fu_upload_dir!(fu)
    dir = fu.global_upload_dir.to_s
    root = File.expand_path(Fu.global_upload_root.to_s)
    expanded = File.expand_path(dir)
    unless expanded == root || expanded.start_with?(root + File::SEPARATOR)
      Rails.logger.warn(
        "[IsolatedComplianceValidationJob] Refusing to cleanup Fu##{fu.id} dir outside upload root: #{expanded}"
      )
      return
    end

    FileUtils.rm_rf(expanded) if File.directory?(expanded)
  end

  # Persistence of the failure row must not raise out of the rescue handler.
  def record_failure_safely(task_id, error, schema_id, original_filename, fu_id, fragments = nil)
    fu = fu_id.present? ? Fu.find_by(id: fu_id) : nil
    StandaloneComplianceCheckRecorder.record_failed!(
      task_id: task_id,
      error_message: error.to_s,
      filename: fu&.name.presence || fu&.upload_file_name.presence || original_filename,
      schema_id: schema_id,
      user_id: fu&.user_id,
      source_url: fu&.url.presence,
      fu_id: fu_id,
      admin_run: fu ? ActiveModel::Type::Boolean.new.cast(fu.admin_run) : false,
      creator_ip: fu&.creator_ip,
      fragments: fragments
    )
  rescue StandardError => record_error
    Rails.logger.error(
      "[IsolatedComplianceValidationJob] Could not record failed check: " \
      "#{record_error.class}: #{record_error.message}"
    )
  end

  def mark_fu_validated(fu_id)
    return if fu_id.blank?

    fu = Fu.find_by(id: fu_id)
    return unless fu

    fu.update!(status: 'validated')
  rescue StandardError => e
    Rails.logger.warn("[IsolatedComplianceValidationJob] Could not update Fu##{fu_id}: #{e.message}")
  end

  def mark_fu_failed(fu_id, _message)
    return if fu_id.blank?

    fu = Fu.find_by(id: fu_id)
    return unless fu

    fu.update!(status: 'validation_failed')
  rescue StandardError => e
    Rails.logger.warn("[IsolatedComplianceValidationJob] Could not update Fu##{fu_id}: #{e.message}")
  end

  def broadcast(task_id, payload)
    ActionCable.server.broadcast("isolated_compliance_#{task_id}", payload)
  end

  def write_status(task_id, payload)
    IsolatedComplianceStatusStore.write(task_id, payload)
  end

  def cleanup_file(path)
    return if path.blank?
    FileUtils.rm_f(path) if File.exist?(path)
  rescue StandardError => e
    Rails.logger.warn("[IsolatedComplianceValidationJob] Could not cleanup temp file #{path}: #{e.message}")
  end
end
