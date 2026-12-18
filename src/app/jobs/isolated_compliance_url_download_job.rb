# frozen_string_literal: true

class IsolatedComplianceUrlDownloadJob < ApplicationJob
  queue_as :default

  PROGRESS_MIN_INTERVAL = 0.5
  DOWNLOAD_MESSAGE = 'Downloading file...'
  FRAGMENTS_DOWNLOAD_MESSAGE = 'Downloading fragments file...'

  def perform(fu_id)
    fu = Fu.find_by(id: fu_id)
    unless fu
      Rails.logger.error("[IsolatedComplianceUrlDownloadJob] Fu##{fu_id} not found")
      return
    end

    task_id = fu.compliance_task_id
    raise ArgumentError, "Fu##{fu.id} has no compliance_task_id" if task_id.blank?
    raise ArgumentError, "Fu##{fu.id} has no url" if fu.url.blank?
    raise ArgumentError, "Fu##{fu.id} has no compliance_schema_id" if fu.compliance_schema_id.blank?

    tmp_path = obtain_file!(task_id, fu)
    detected_format = ComplianceFileCheckQueueService.validate_downloaded_file!(tmp_path)
    # The optional ATAC fragments file comes next, while the dataset Fu is still "downloading": a restart
    # (InterruptedJobRecovery) then runs this whole job again rather than validating without it.
    fragments_fu = ComplianceFragmentsInput.for_task(task_id, exclude_fu_id: fu.id)
    obtain_fragments_file!(task_id, fragments_fu) if fragments_fu&.url.present?
    final_path = rename_downloaded_file!(tmp_path, task_id, detected_format)
    finalize_downloaded_fu!(fu, final_path, detected_format)

    # Run validation on this same worker immediately after download so files do
    # not accumulate behind a FIFO backlog of other downloads on the default queue.
    started_payload = {
      status: 'queued',
      task_id: task_id,
      progress: 5,
      message: 'Starting validation...',
      fu_id: fu.id
    }
    write_and_broadcast(task_id, started_payload)

    IsolatedComplianceValidationJob.perform_now(
      task_id,
      fu.file_path.to_s,
      fu.compliance_schema_id,
      fu.name,
      fu_id: fu.id
    )
  rescue ComplianceFileCheckQueueService::UnsupportedFormatError => e
    fail_task(fu, e.message, error_code: ComplianceFileCheckQueueService::UNSUPPORTED_FORMAT_ERROR_CODE)
  rescue StandardError => e
    fail_task(fu, e.message)
    Rails.logger.error("[IsolatedComplianceUrlDownloadJob] #{e.class}: #{e.message}")
    Rails.logger.error(e.backtrace.join("\n")) if e.backtrace
  end

  def finalize_downloaded_fu!(fu, current_path, detected_format)
    parsed_url = URI.parse(fu.url.to_s.strip)
    original_filename = fu.name.presence || File.basename(parsed_url.path).presence || File.basename(current_path)
    extension = ComplianceFileCheckQueueService.extension_for_format(detected_format)
    input_filename = "input_file#{extension}"

    fu.update!(
      upload_file_name: input_filename,
      upload_file_size: File.size(current_path),
      name: original_filename,
      status: 'validating'
    )

    fu_dir = fu.upload_dir.to_s
    FileUtils.mkdir_p(fu_dir)
    dest = File.join(fu_dir, fu.upload_file_name)
    FileUtils.mv(current_path, dest)
    fu
  end

  private

  def temp_dir
    shared_root = ENV['UPLOAD_DATA_DIR'].presence || ENV['USER_DATA_DIR'].presence || '/data/asap2/fus'
    dir = File.join(shared_root, 'isolated_compliance_uploads')
    FileUtils.mkdir_p(dir)
    dir
  end

  # Prefer a local disk copy for ASAP get_file URLs (public projects in batch),
  # otherwise HTTP download. Local failures on get_file URLs are not retried via HTTP.
  def obtain_file!(task_id, fu, path: File.join(temp_dir, "#{task_id}.download"), message: DOWNLOAD_MESSAGE)
    begin
      result = LocalAsapGetFileCopyService.copy_if_get_file_url!(
        fu: fu,
        url: fu.url,
        dest_path: path
      )
      if result == :copied
        size = File.size(path)
        report_download_progress(task_id, size, size, message: message)
        return path
      end
    rescue StandardError => e
      if local_get_file_url?(fu.url)
        raise ArgumentError, "Local ASAP get_file copy failed: #{e.message}"
      end
      raise
    end

    download_remote_file!(task_id, fu.url, dest_path: path, message: message)
  end

  def fragments_temp_path(task_id)
    File.join(temp_dir, "#{task_id}.fragments.download")
  end

  # Same sources, URL guard and size limit as the dataset; stored as the fragments Fu's input_file.tsv.bgz.
  # Its content (bgzip, columns, barcodes) is checked during validation, not here.
  def obtain_fragments_file!(task_id, fragments_fu)
    path = begin
      obtain_file!(task_id, fragments_fu, path: fragments_temp_path(task_id), message: FRAGMENTS_DOWNLOAD_MESSAGE)
    rescue StandardError => e
      raise ArgumentError, "Fragments file: #{e.message}"
    end
    raise ArgumentError, 'Fragments file: the downloaded file is empty' unless File.size?(path)

    dir = fragments_fu.upload_dir.to_s
    FileUtils.mkdir_p(dir)
    FileUtils.mv(path, File.join(dir, ComplianceFragmentsInput::INPUT_FILENAME))
    FileUtils.rm_f(resume_info_path(path))
    fragments_fu.update!(
      upload_file_name: ComplianceFragmentsInput::INPUT_FILENAME,
      upload_file_size: File.size(File.join(dir, ComplianceFragmentsInput::INPUT_FILENAME)),
      status: ComplianceFragmentsInput::STATUS_DOWNLOADED
    )
    fragments_fu
  end

  def local_get_file_url?(url)
    u = URI.parse(url.to_s)
    u.path.to_s.match?(LocalAsapGetFileCopyService::GET_FILE_PATH_RE)
  rescue URI::InvalidURIError
    false
  end

  # Every hop is checked by OutboundUrlGuard (SSRF protection); Broad SCP download endpoints
  # 302 to a short-lived GCS signed URL, which is public and gets no Authorization header.
  #
  # A connection cut mid-file (EBI's FTP over HTTPS closes long transfers) is resumed with a Range request from
  # the bytes already on disk, guarded by If-Range (ETag or Last-Modified) and by the total size in Content-Range,
  # so a file that changed in between is downloaded again from the start rather than spliced. A server that
  # ignores Range answers 200, and the file starts over too. The download gives up after MAX_STALLED_RESUMES
  # interruptions in a row with no new bytes, or MAX_RESUMES in all.
  #
  # The partial file and a sidecar (<path>.resume.json: URL, total, validator) stay on disk, so when the worker
  # restarts mid-download, InterruptedJobRecovery runs the job again and it resumes from there rather than from 0.
  MAX_RESUMES = 20
  MAX_STALLED_RESUMES = 3
  RESUME_DELAYS_SEC = [2, 5, 15, 30, 60].freeze
  CONTENT_RANGE_RE = %r{\Abytes\s+(\d+)-(\d+)/(\d+|\*)\z}i

  def download_remote_file!(task_id, url, dest_path: nil, message: DOWNLOAD_MESSAGE)
    state = { path: dest_path.presence || File.join(temp_dir, "#{task_id}.download"), task_id: task_id,
              message: message, downloaded: 0, received: 0, total: nil, validator: nil, last_report_at: 0.0 }
    restore_partial_download!(state, url)
    resumes = 0
    stalled = 0

    loop do
      break if state[:total] && state[:downloaded] == state[:total]

      received_before = state[:received]
      begin
        download_attempt!(url, state)
        break
      rescue OutboundHttp::Interrupted, OutboundHttp::HttpError => e
        if e.is_a?(OutboundHttp::HttpError)
          # Asked to resume at the very end of the file: it was already whole.
          break if e.code == '416' && state[:total] && state[:downloaded] == state[:total]
          # Only a server error while resuming is worth another try; a first answer of 4xx/5xx is final.
          raise unless state[:downloaded].positive? && e.code.start_with?('5')
        end

        stalled = state[:received] > received_before ? 0 : stalled + 1
        resumes += 1
        raise ArgumentError, e.message if resumes > MAX_RESUMES || stalled >= MAX_STALLED_RESUMES

        Rails.logger.warn(
          "[IsolatedComplianceUrlDownloadJob] task=#{task_id} interrupted at #{state[:downloaded]}" \
          "/#{state[:total] || '?'} bytes (#{e.message}); resume #{resumes}/#{MAX_RESUMES}"
        )
        pause_before_resume(stalled)
      end
    end

    # A file cut short would otherwise be checked as it is and reported as an unsupported format.
    if state[:total] && state[:downloaded] != state[:total]
      raise ArgumentError,
            "The download was incomplete: received #{state[:downloaded]} of #{state[:total]} bytes. Please try again."
    end

    report_download_progress(task_id, state[:downloaded], state[:total], message: message)
    state[:path]
  end

  # One GET, from byte 0 or from state[:downloaded] with a Range header; updates state as bytes arrive.
  def download_attempt!(url, state)
    max_size = ComplianceFileCheckQueueService::MAX_UPLOAD_SIZE
    resuming = state[:downloaded].positive?
    headers_for = lambda do |hop_url|
      headers = authorization_headers_for(hop_url)
      return headers unless resuming

      headers = headers.merge('Range' => "bytes=#{state[:downloaded]}-")
      state[:validator] ? headers.merge('If-Range' => state[:validator]) : headers
    end

    OutboundHttp.get(url, headers_for: headers_for) do |response, _target, _final_url|
      mode = 'ab'
      if response.code.to_s == '206'
        start, total = parse_content_range(response['Content-Range'])
        if start != state[:downloaded] || (state[:total] && total && total != state[:total])
          raise ArgumentError, 'The remote server resumed the download at the wrong place. Please try again.'
        end
      else
        # A fresh download, or the server sent the whole file (Range ignored, or the file changed): start over.
        mode = 'wb'
        state[:downloaded] = 0
        total = response['Content-Length'].to_i
        total = nil unless total.positive?
        state[:validator] = resume_validator(response)
        write_resume_info!(state, url, total)
      end
      state[:total] = total
      raise ArgumentError, 'Remote file is too large' if total && total > max_size

      report_download_progress(state[:task_id], state[:downloaded], total, message: state[:message])

      File.open(state[:path], mode) do |file|
        response.read_body do |chunk|
          raise ArgumentError, 'Remote file is too large' if state[:downloaded] + chunk.bytesize > max_size

          file.write(chunk)
          state[:downloaded] += chunk.bytesize
          state[:received] += chunk.bytesize
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          next unless now - state[:last_report_at] >= PROGRESS_MIN_INTERVAL

          state[:last_report_at] = now
          report_download_progress(state[:task_id], state[:downloaded], total, message: state[:message])
        end
      end
    end
  end

  # [first byte, total size or nil] of a 206 answer.
  def parse_content_range(value)
    match = CONTENT_RANGE_RE.match(value.to_s.strip)
    raise ArgumentError, 'The remote server resumed the download without a valid Content-Range' unless match

    [match[1].to_i, match[3] == '*' ? nil : match[3].to_i]
  end

  # If-Range needs a strong ETag; otherwise Last-Modified. Without either, resuming relies on the total size alone.
  def resume_validator(response)
    etag = response['ETag'].to_s.strip
    return etag if etag.present? && !etag.start_with?('W/')

    response['Last-Modified'].to_s.strip.presence
  end

  def resume_info_path(path)
    "#{path}.resume.json"
  end

  def write_resume_info!(state, url, total)
    info = { url: url.to_s, total: total, validator: state[:validator] }
    tmp = "#{resume_info_path(state[:path])}.tmp"
    File.write(tmp, JSON.generate(info))
    File.rename(tmp, resume_info_path(state[:path]))
  end

  # Picks up a partial file left by an interrupted run of this job when its sidecar names the same URL and gives
  # something to check the rest against (a validator or the total size); otherwise starts from an empty file.
  def restore_partial_download!(state, url)
    path = state[:path]
    info = JSON.parse(File.read(resume_info_path(path))) if File.exist?(resume_info_path(path))
    size = File.size?(path).to_i
    total = info && info['total'].is_a?(Integer) ? info['total'] : nil
    usable = info && info['url'] == url.to_s && size.positive? && (total.nil? || size <= total) &&
             (total || info['validator'].present?)
    unless usable
      FileUtils.rm_f(resume_info_path(path))
      File.binwrite(path, '')
      return
    end

    state.merge!(downloaded: size, total: total, validator: info['validator'].presence)
    Rails.logger.info(
      "[IsolatedComplianceUrlDownloadJob] task=#{state[:task_id]} resuming a previous run's download at " \
      "#{size}/#{total || '?'} bytes"
    )
    report_download_progress(state[:task_id], size, total, message: state[:message])
  rescue JSON::ParserError, SystemCallError
    FileUtils.rm_f(resume_info_path(path))
    File.binwrite(path, '')
  end

  def pause_before_resume(stalled)
    sleep(RESUME_DELAYS_SEC[[stalled, RESUME_DELAYS_SEC.size - 1].min])
  end

  def authorization_headers_for(url)
    auth = ExternalCatalog::BroadScpCatalog.authorization_header_for!(url)
    auth ? { 'Authorization' => auth } : {}
  rescue ExternalCatalog::BroadScpCatalog::MissingAccessToken => e
    raise ArgumentError, e.message
  end

  def rename_downloaded_file!(path, task_id, detected_format)
    extension = ComplianceFileCheckQueueService.extension_for_format(detected_format)
    final_path = File.join(temp_dir, "#{task_id}#{extension}")
    FileUtils.mv(path, final_path)
    FileUtils.rm_f(resume_info_path(path))
    final_path
  end

  def report_download_progress(task_id, downloaded, total, message: DOWNLOAD_MESSAGE)
    transfer_progress = if total.to_i.positive?
                          ((downloaded.to_f / total) * 100).round
                        end

    payload = {
      status: 'downloading',
      task_id: task_id,
      progress: 0,
      transfer_progress: transfer_progress,
      transfer_downloaded: downloaded,
      transfer_total: total,
      message: message
    }.compact

    write_and_broadcast(task_id, payload)
  end

  def write_and_broadcast(task_id, payload)
    IsolatedComplianceStatusStore.write(task_id, payload)
    ActionCable.server.broadcast("isolated_compliance_#{task_id}", payload)
  end

  def fail_task(fu, message, error_code: nil)
    task_id = fu&.compliance_task_id
    fu&.update(status: 'download_failed')
    cleanup_temp_download_artifacts!(task_id)
    return if task_id.blank?

    payload = {
      status: 'failed',
      task_id: task_id,
      message: message,
      error: message
    }
    payload[:error_code] = error_code if error_code.present?
    write_and_broadcast(task_id, payload)
    record_download_failure(fu, message)
    cleanup_remote_download_fu!(fu)
    ComplianceFragmentsInput.cleanup_remote!(task_id)
  end

  # Partial downloads (e.g. aborted at MAX_UPLOAD_SIZE) live under
  # isolated_compliance_uploads until moved into the Fu dir. Remove them on failure
  # so large aborted transfers do not fill the disk.
  def cleanup_temp_download_artifacts!(task_id)
    return if task_id.blank?

    [
      File.join(temp_dir, "#{task_id}.download"),
      resume_info_path(File.join(temp_dir, "#{task_id}.download")),
      fragments_temp_path(task_id),
      resume_info_path(fragments_temp_path(task_id)),
      *ComplianceFileCheckQueueService::FORMAT_EXTENSIONS.values.map { |ext| File.join(temp_dir, "#{task_id}#{ext}") }
    ].each { |path| FileUtils.rm_f(path) }
  rescue StandardError => e
    Rails.logger.warn(
      "[IsolatedComplianceUrlDownloadJob] Could not cleanup temp download for " \
      "task=#{task_id}: #{e.class}: #{e.message}"
    )
  end

  def cleanup_remote_download_fu!(fu)
    return unless fu
    return if fu.url.to_s.strip.blank?

    dir = fu.global_upload_dir.to_s
    root = File.expand_path(Fu.global_upload_root.to_s)
    expanded = File.expand_path(dir)
    if expanded == root || expanded.start_with?(root + File::SEPARATOR)
      FileUtils.rm_rf(expanded) if File.directory?(expanded)
    end
    fu.destroy!
  rescue StandardError => e
    Rails.logger.warn(
      "[IsolatedComplianceUrlDownloadJob] Could not cleanup remote download Fu##{fu&.id}: " \
      "#{e.class}: #{e.message}"
    )
  end

  def record_download_failure(fu, message)
    return unless fu

    StandaloneComplianceCheckRecorder.record_failed!(
      task_id: fu.compliance_task_id,
      error_message: message,
      filename: fu.name.presence || fu.upload_file_name,
      schema_id: fu.compliance_schema_id,
      user_id: fu.user_id,
      source_url: fu.url.presence,
      fu_id: fu.id,
      admin_run: ActiveModel::Type::Boolean.new.cast(fu.admin_run),
      creator_ip: fu.creator_ip,
      fragments: ComplianceFragmentsInput.describe(ComplianceFragmentsInput.for_task(fu.compliance_task_id, exclude_fu_id: fu.id))
    )
  rescue StandardError => e
    Rails.logger.error(
      "[IsolatedComplianceUrlDownloadJob] Could not record failed download: " \
      "#{e.class}: #{e.message}"
    )
  end
end
