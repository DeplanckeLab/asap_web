# frozen_string_literal: true

require 'fileutils'

# Unfinished browser uploads of the standalone file check (/compliance/file-check): a dataset or its fragments file
# being sent in chunks (FusController#upload_chunk, status "uploading"; URL downloads are not counted). Each can
# reach ComplianceFileCheckQueueService::MAX_UPLOAD_SIZE, so:
# - a signed-in user or a guest browser session has at most MAX_PER_ACTOR of them at a time, and a guest address at
#   most MAX_PER_GUEST_IP (a guest can start new sessions); an actor at its limit first loses its own uploads idle
#   for ACTOR_IDLE;
# - an upload idle for MAX_IDLE is deleted with its file by expire!, which Solid Queue runs every hour
#   (config/recurring.yml). A page that resumes it after that starts a new upload.
# An upload is idle from its last chunk: the later of the Fu's updated_at and the time its file was last written
# (a chunk appends to the file without saving the Fu).
class ComplianceUnfinishedUploads
  MAX_PER_ACTOR = 3
  MAX_PER_GUEST_IP = 10
  ACTOR_IDLE = 1.hour
  MAX_IDLE = 24.hours

  class << self
    def scope
      upload_type_id = UploadType.id_for('compliance_file_check')
      return Fu.none if upload_type_id.blank?

      Fu.where(upload_type: upload_type_id, status: 'uploading', project_id: nil, url: [nil, ''])
    end

    # Raises ArgumentError (a 422 refusal of the upload) when this actor may not start another upload.
    def check_new_upload!(user:, sandbox_key:, ip:, admin: false)
      return if admin

      own = user ? scope.where(user_id: user.id) : scope.where(user_id: nil, project_key: sandbox_key.to_s)
      expire!(own, older_than: ACTOR_IDLE) if own.count >= MAX_PER_ACTOR
      if own.count >= MAX_PER_ACTOR
        raise ArgumentError, "You already have #{MAX_PER_ACTOR} unfinished file-check uploads: finish one of them " \
                             '(run the check again on the same file to resume it) or start again in an hour'
      end
      return if user || ip.blank?
      return if scope.where(user_id: nil, creator_ip: ip.to_s).count < MAX_PER_GUEST_IP

      raise ArgumentError, 'Too many unfinished file-check uploads from this address: finish one of them or try again later'
    end

    # Deletes the uploads of relation idle for longer than older_than, with their files; returns how many.
    def expire!(relation = scope, older_than: MAX_IDLE, logger: Rails.logger)
      root = File.expand_path(Fu.global_upload_root.to_s)
      removed = 0
      cutoff = older_than.ago
      relation.where('fus.updated_at < ?', cutoff).find_each do |fu|
        dir = File.expand_path(fu.global_upload_dir.to_s)
        unless dir.start_with?(root + File::SEPARATOR) && File.basename(dir) == fu.id.to_s
          logger&.warn("[ComplianceUnfinishedUploads] Fu##{fu.id}: upload dir outside #{root}, not removed")
          next
        end
        next if last_write(dir) >= cutoff

        FileUtils.rm_rf(dir)
        InputFileSha256.clear_state!(fu.id)
        fu.destroy!
        removed += 1
      rescue StandardError => e
        logger&.warn("[ComplianceUnfinishedUploads] Fu##{fu.id} not removed: #{e.class}: #{e.message}")
      end
      logger&.info("[ComplianceUnfinishedUploads] removed #{removed} unfinished file-check uploads") if removed.positive?
      removed
    end

    private

    # When a file of the upload dir was last written (Time at 0 when there is none).
    def last_write(dir)
      return Time.at(0) unless File.directory?(dir)

      Dir.children(dir).filter_map do |name|
        path = File.join(dir, name)
        File.lstat(path).mtime if File.file?(path) && !File.symlink?(path)
      end.push(Time.at(0)).max
    end
  end
end
