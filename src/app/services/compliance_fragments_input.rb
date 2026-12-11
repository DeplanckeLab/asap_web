# frozen_string_literal: true

require 'uri'

# The optional ATAC fragments file of a standalone scFAIR file check (/compliance/file-check and
# GET /api/compliance/checks). schema_atac.md "scATAC-seq assets": "Exactly one fragments file MUST be submitted
# with the dataset"; the check takes it only for that, and checks it only when given (FragmentsFileValidator,
# the same checks as project validation).
#
# The file is held by its own Fu of the compliance_file_check upload type. An uploaded one can serve several checks
# (re-runs, or another dataset): each check is given its id (the job's fragments_fu_id, recorded on the dataset Fu
# as compliance_fragments_fu_id for InterruptedJobRecovery), and the Fu carries the compliance_task_id of the newest.
# A URL check has its own fragments Fu, found by the check's compliance_task_id. It is stored as
# input_file.tsv.bgz whether named .tsv.bgz or .tsv.gz (its content is checked as bgzip either way), a name no
# dataset can have (ComplianceFileCheckQueueService::ALLOWED_EXTENSIONS):
# - browser upload: chunked upload through /fus/upload_chunk with compliance_input=fragments (statuses uploading,
#   uploaded); kept after validation, as the uploaded dataset is;
# - URL: created with the dataset Fu (status pending), downloaded by IsolatedComplianceUrlDownloadJob after the
#   dataset (status downloaded), deleted with the dataset Fu after validation or on failure.
# Its statuses are never downloading or validating, so the in-flight limit, the API in-progress lookup and
# InterruptedJobRecovery see only the dataset Fu.
class ComplianceFragmentsInput
  UPLOAD_PARAM_VALUE = 'fragments'
  INPUT_FILENAME = 'input_file.tsv.bgz'
  DEFAULT_NAME = 'fragments.tsv.bgz'
  STATUS_PENDING = 'pending'
  STATUS_DOWNLOADED = 'downloaded'
  # Same extensions as the project fragments asset (dna_accessibility upload): .tsv.bgz and .tsv.gz.
  ALLOWED_EXTENSIONS = DnaAccessibilityFinalizeService.asset_config_for('dna_accessibility')[:allowed_extensions].freeze

  class << self
    # True for /fus/upload_chunk?compliance_input=fragments.
    def upload_param?(value)
      value.to_s.strip == UPLOAD_PARAM_VALUE
    end

    def allowed_extension?(filename)
      ALLOWED_EXTENSIONS.include?(DnaAccessibilityFinalizeService.extension_for(filename))
    end

    def unsupported_extension_message
      "The fragments file must be a bgzip-compressed #{ALLOWED_EXTENSIONS.join(' or ')} file (schema_atac.md)"
    end

    def validate_upload!(filename:, file_size:)
      raise ArgumentError, unsupported_extension_message unless allowed_extension?(filename)

      max = ComplianceFileCheckQueueService::MAX_UPLOAD_SIZE
      raise ArgumentError, "Invalid fragments file size (max #{max / 1.gigabyte}GB)" if file_size <= 0 || file_size > max
    end

    def fragments_fu?(fu)
      fu.present? && fu.upload_file_name.to_s == INPUT_FILENAME &&
        UploadType.name_for(fu.upload_type) == 'compliance_file_check'
    end

    # The fragments Fu of a check (nil when none was given).
    def for_task(task_id, exclude_fu_id: nil)
      return nil if task_id.blank?

      scope = Fu.where(compliance_task_id: task_id.to_s, upload_file_name: INPUT_FILENAME)
      scope = scope.where.not(id: exclude_fu_id) if exclude_fu_id.present?
      scope.order(id: :desc).detect { |fu| fragments_fu?(fu) }
    end

    # The fragments Fu of a check: the one given by id (an uploaded file, which other checks may share), else the one
    # carrying the check's task id (a URL check, or a job queued before fragments_fu_id was passed). A given file that
    # is gone fails the check rather than running it without its fragments.
    def for_check(task_id, fragments_fu_id: nil, exclude_fu_id: nil)
      return for_task(task_id, exclude_fu_id: exclude_fu_id) if fragments_fu_id.blank?

      fragments_fu = Fu.find_by(id: fragments_fu_id)
      return fragments_fu if fragments_fu?(fragments_fu) && fragments_fu.id.to_s != exclude_fu_id.to_s

      raise ArgumentError, 'The fragments file of this check is missing: upload it again'
    end

    # The URL of the fragments file of a check (nil when none was given or it was uploaded).
    def url_for_task(task_id, exclude_fu_id: nil)
      for_task(task_id, exclude_fu_id: exclude_fu_id)&.url.presence
    end

    # Fragments Fu for a URL check; the download job fetches it after the dataset.
    def create_for_url!(task_id:, url:, dataset_fu:)
      Fu.create!(
        upload_file_name: INPUT_FILENAME,
        upload_file_size: 0,
        name: name_from_url(url),
        status: STATUS_PENDING,
        upload_type: dataset_fu.upload_type,
        user_id: dataset_fu.user_id,
        project_key: dataset_fu.project_key,
        url: url,
        compliance_task_id: task_id,
        admin_run: dataset_fu.admin_run,
        creator_ip: dataset_fu.creator_ip
      )
    end

    # Links a completed browser upload to the check about to run.
    def attach_upload!(fragments_fu, task_id:)
      path = fragments_fu&.file_path
      unless fragments_fu?(fragments_fu) && path && File.file?(path) && File.size(path).positive?
        raise ArgumentError, 'The fragments file upload is missing or incomplete: upload it again'
      end

      fragments_fu.update!(compliance_task_id: task_id)
      fragments_fu
    end

    # { url:, filename: } recorded with the check and shown in its lookup payload.
    def describe(fragments_fu)
      return nil unless fragments_fu

      { url: fragments_fu.url.presence, filename: fragments_fu.name.presence || DEFAULT_NAME }.compact
    end

    # Deletes the fragments Fu of a URL check with its files. An uploaded fragments file (no URL) is kept, as the
    # uploaded dataset is.
    def cleanup_remote!(task_id, logger: Rails.logger)
      Fu.where(compliance_task_id: task_id.to_s, upload_file_name: INPUT_FILENAME).where.not(url: [nil, '']).find_each do |fu|
        next unless fragments_fu?(fu)

        dir = File.expand_path(fu.global_upload_dir.to_s)
        root = File.expand_path(Fu.global_upload_root.to_s)
        FileUtils.rm_rf(dir) if dir.start_with?(root + File::SEPARATOR) && File.directory?(dir)
        fu.destroy!
      end
    rescue StandardError => e
      logger&.warn("[ComplianceFragmentsInput] Could not clean up the fragments file of task #{task_id}: #{e.class}: #{e.message}")
    end

    def name_from_url(url)
      name = File.basename(URI.parse(url.to_s).path.to_s)
      name = name.gsub(/[()\[\]#?$]/, '')
      name.present? && name != '/' ? name : DEFAULT_NAME
    rescue URI::InvalidURIError
      DEFAULT_NAME
    end
  end
end
