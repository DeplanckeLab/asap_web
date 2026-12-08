# frozen_string_literal: true

require 'shellwords'
require 'fileutils'
require 'digest'
require 'tempfile'
require 'find'
require 'securerandom'

class ProjectS3Archive
  # Objects smaller than this cannot hold a project (an empty gzip stream is ~29 bytes).
  MIN_ARCHIVE_BYTES = 1024

  # The EPFL S3 bucket holding project archives: the single definition, used by Basic, StorageUsageReport
  # and rake tasks. The bucket name is an identifier, not a credential (credentials come from
  # Basic.get_s3_settings), hence the gitleaks:allow marker.
  BUCKET_CONFIG = {
    key: '20000-af8a16d143d9920a26869b30700c3da4', # gitleaks:allow
    endpoint: 'https://s3.epfl.ch',
    region: 'us-west-2'
  }.freeze

  class << self
    def bucket_config
      BUCKET_CONFIG
    end

    # Size in bytes of the project's archive object on S3, or nil when there is none, it is
    # too small to be a real archive, or S3 cannot be reached. One HEAD request; no download.
    def remote_archive_size(project, s3b: bucket_config)
      s3_client = Basic.connect_s3(s3b, Basic.get_s3_settings)
      size = s3_client.head_object(bucket: s3b[:key], key: project.key).content_length.to_i
      if size < MIN_ARCHIVE_BYTES
        Rails.logger.warn("[archive] ignoring S3 object of #{size} bytes for project=#{project.id} key=#{project.key}")
        return nil
      end
      size
    rescue StandardError => e
      Rails.logger.info("[archive] no S3 archive for project=#{project.id} key=#{project.key}: #{e.class} #{e.message}")
      nil
    end

    def archive!(project, s3b: bucket_config, dry_run: false)
      demo_id = guided_tour_demo_project_id
      if demo_id.present? && project.id == demo_id
        Rails.logger.info("[archive] skip guided-tour demo project id=#{project.id} key=#{project.key} public_id=#{project.public_id.inspect}")
        return :exempt
      end

      if project.legacy_asap_old?
        Rails.logger.info("[archive] skip ASAP v1 project id=#{project.id} key=#{project.key} (data on asap-old)")
        return :legacy_asap_old
      end

      base_dir = Pathname.new(ENV.fetch('USER_DATA_DIR')) + project.user_id.to_s
      project_dir = base_dir + project.key
      local_ready = File.directory?(project_dir) && directory_non_empty?(project_dir)

      unless local_ready
        if project.archive_status_id == 2 && mark_archived_from_s3_if_present!(project, s3b)
          return :already_on_s3
        end
        return :missing_local_dir unless File.directory?(project_dir)
        return :empty_local_dir
      end

      if dry_run
        Rails.logger.info("[archive][dry-run] would archive project=#{project.id} key=#{project.key}")
        return :dry_run
      end

      if Rails.env.development?
        Rails.logger.info("[archive] development: skip S3 upload and local archive for project=#{project.id} key=#{project.key}")
        return :development_skipped
      end

      archive_file = Pathname.new("#{project_dir}.tgz")
      File.delete(archive_file) if File.exist?(archive_file)

      project.update_archive_metadata!(archive_status_id: 2)
      broadcast_archive_status(project, 'archiving')
      include_project_fus(project, project_dir)

      # pipefail: without it the pipeline reports only pigz's status, so a failing tar
      # (unreadable file, vanished dir, full disk) produced a tiny empty .tgz that passed.
      tar_cmd = "tar -cf - -C #{Shellwords.escape(base_dir.to_s)} #{Shellwords.escape(project.key)} | " \
                "pigz -9 -p 32 > #{Shellwords.escape(archive_file.to_s)}"
      tar_out = `bash -o pipefail -c #{Shellwords.escape(tar_cmd)} 2>&1`
      raise "Archive command failed for #{project.key}: #{tar_out.to_s.strip}" unless $?.success?

      # Verify the local archive BEFORE uploading: the upload replaces the only S3 copy
      # (bucket versioning is off), so a bad archive must never reach S3.
      verify_local_archive!(project, archive_file)

      local_md5 = file_md5_hex(archive_file)

      s3_obj = Basic.write_file_on_s3(s3b, archive_file.to_s, { key: project.key, md5: local_md5 })
      raise "S3 upload failed for #{project.key}" unless s3_obj

      h_s3_settings = Basic.get_s3_settings
      s3_client = Basic.connect_s3(s3b, h_s3_settings)
      local_size = File.size(archive_file).to_i
      remote_head = s3_client.head_object(bucket: s3b[:key], key: project.key)
      remote_size = remote_head.content_length.to_i
      raise "S3 and local archive size mismatch for #{project.key}" unless local_size == remote_size

      remote_md5 = s3_object_md5_hex(s3_client, bucket: s3b[:key], key: project.key)
      raise "S3 and local archive MD5 mismatch for #{project.key}" unless local_md5 == remote_md5

      File.delete(archive_file) if File.exist?(archive_file)
      FileUtils.rm_r(project_dir) if File.exist?(project_dir)
      project.update_archive_metadata!(archive_status_id: 3, disk_size_archived: remote_size)
      broadcast_archive_status(project, 'archived', project_archived: true)
      :archived
    rescue StandardError => e
      Rails.logger.error("[archive] project=#{project.id} key=#{project.key} error=#{e.class} #{e.message}")
      # A leftover .tgz next to the project dir is read as "archive in progress / restorable".
      File.delete(archive_file) if defined?(archive_file) && archive_file && File.exist?(archive_file)
      if project.archive_status_id == 2
        project.update_archive_metadata!(archive_status_id: 1)
        broadcast_archive_status(project, 'failed')
      end
      :failed
    end

    # Raises unless +archive_file+ is a readable gzip'd tar of at least MIN_ARCHIVE_BYTES whose
    # entries live under "<project.key>/" and include at least one regular file.
    def verify_local_archive!(project, archive_file)
      path = archive_file.to_s
      size = File.exist?(path) ? File.size(path).to_i : 0
      if size < MIN_ARCHIVE_BYTES
        raise "Archive file for #{project.key} is #{size} bytes (minimum #{MIN_ARCHIVE_BYTES}); not uploading"
      end

      `gzip -t #{Shellwords.escape(path)} 2>&1`
      raise "Archive gzip check failed for #{project.key}" unless $?.success?

      listing = `bash -o pipefail -c #{Shellwords.escape("gunzip -c #{Shellwords.escape(path)} | tar -tvf -")} 2>/dev/null`
      raise "Archive listing failed for #{project.key}" unless $?.success?

      entries = listing.lines
      prefix = "#{project.key}/"
      names = entries.map { |l| l.split(/\s+/, 6)[5].to_s.strip }
      unless names.any? && names.all? { |n| n == project.key || n.start_with?(prefix) }
        raise "Archive for #{project.key} has unexpected entries (#{names.first(3).inspect})"
      end
      unless entries.any? { |l| l.start_with?('-') }
        raise "Archive for #{project.key} contains no files"
      end

      true
    end

    def include_project_fus(project, project_dir)
      upload_data_dir = Pathname.new(Fu.global_upload_root)
      project_fus_dir = project_dir + 'fus'
      FileUtils.mkdir_p(project_fus_dir) unless File.exist?(project_fus_dir)

      input_file = Dir.entries(project_dir).find { |entry| File.symlink?(project_dir + entry) && entry.match(/^input/) }
      destination_file = File.readlink(project_dir + input_file) if input_file

      Fu.where(project_id: project.id).order(id: :desc).each do |fu|
        fu_dir = fu.upload_dir
        next unless File.exist?(fu_dir.to_s)

        target_fu_dir = project_fus_dir + fu.id.to_s
        if fu_dir.to_s != target_fu_dir.to_s
          unless File.exist?(target_fu_dir)
            FileUtils.cp_r(fu_dir, project_fus_dir)
            Dir.glob(File.join(target_fu_dir.to_s, '**', '*')).each do |entry|
              next unless File.exist?(entry) && File.symlink?(entry)

              symlink_target = File.realpath(entry)
              FileUtils.rm(entry)
              FileUtils.cp_r(symlink_target, entry)
            end
          end
        end

        global_fu_dir = upload_data_dir + fu.id.to_s
        if File.exist?(global_fu_dir.to_s) && File.exist?(target_fu_dir.to_s)
          FileUtils.rm_r(global_fu_dir)
        end
      end

      return unless destination_file.present? && input_file.present?

      Dir.chdir(project_dir) do
        new_destination_file = destination_file.to_s
        new_destination_file = new_destination_file.sub(/^#{Regexp.escape(upload_data_dir.to_s)}/, './fus')
        project_fus_abs = (project_dir + 'fus').to_s
        new_destination_file = new_destination_file.sub(/^#{Regexp.escape(project_fus_abs)}/, './fus')
        if File.exist?(new_destination_file)
          FileUtils.ln_sf(new_destination_file, project_dir + input_file)
        end
      end
    end

    def file_md5_hex(filepath)
      Digest::MD5.file(filepath.to_s).hexdigest
    end

    def s3_object_md5_hex(s3_client, bucket:, key:)
      Tempfile.create(['archive-md5-check', '.tgz']) do |tmpfile|
        tmpfile.close
        project_ref = Struct.new(:key).new(key)
        download_ok = Basic.write_file_from_s3(s3_client, bucket, project_ref, tmpfile.path)
        raise "S3 download failed for MD5 verification key=#{key}" unless download_ok

        Digest::MD5.file(tmpfile.path).hexdigest
      end
    end

    def directory_non_empty?(path)
      return false unless File.directory?(path)

      Dir.children(path.to_s).any?
    rescue StandardError
      false
    end

    def directory_size_bytes(path)
      return 0 unless File.exist?(path)

      total = 0
      Find.find(path.to_s) do |entry|
        next unless File.file?(entry)

        total += File.size(entry).to_i
      rescue StandardError
        next
      end
      total
    end

    def directory_latest_mtime(path)
      return nil unless File.exist?(path)

      latest = File.lstat(path).mtime
      Find.find(path.to_s) do |entry|
        mtime = File.lstat(entry).mtime
        latest = mtime if mtime > latest
      rescue StandardError
        next
      end
      latest
    end

    def retrieve_project_snapshot_from_s3(project, s3_client:, s3_bucket:, tmp_dir:)
      FileUtils.rm_r(tmp_dir) if File.exist?(tmp_dir)
      FileUtils.mkdir_p(tmp_dir)

      archive_path = tmp_dir + "#{project.key}.tgz"
      project_ref = Struct.new(:key).new(project.key)
      downloaded = Basic.write_file_from_s3(s3_client, s3_bucket, project_ref, archive_path.to_s)
      return nil unless downloaded && File.exist?(archive_path) && File.size(archive_path).to_i.positive?

      cmd = "cd #{Shellwords.escape(tmp_dir.to_s)} && pigz -p 8 -dc #{Shellwords.escape(archive_path.to_s)} | tar -xf -"
      `#{cmd}`
      return nil unless $?.success?

      restored_dir = tmp_dir + project.key
      return nil unless File.exist?(restored_dir)

      {
        restored_dir: restored_dir,
        restored_mtime: directory_latest_mtime(restored_dir)
      }
    end

    # Download the project S3 .tgz to a temp file, extract a single member into +dest_path+,
    # then delete the temp archive. Does not write into the project storage dir and does not
    # change archive_status_id (no official unarchive).
    #
    # +member_rel+ is project-relative (e.g. parsing/output.loom). Archive members are
    # stored as "#{project.key}/#{member_rel}".
    def extract_member_to!(project, member_rel:, dest_path:, s3b: bucket_config)
      rel = member_rel.to_s.sub(%r{\A/+}, '')
      raise ArgumentError, 'member_rel is blank' if rel.blank?
      raise ArgumentError, "Unsafe member_rel=#{member_rel.inspect}" if rel.include?('..')

      member = "#{project.key}/#{rel}"
      dest = Pathname.new(dest_path.to_s)
      FileUtils.mkdir_p(dest.dirname)

      tmp_root = Pathname.new(
        ENV['UPLOAD_DATA_DIR'].presence || ENV['USER_DATA_DIR'].presence || Dir.tmpdir
      ).join('asap_archive_member_extract')
      FileUtils.mkdir_p(tmp_root)
      archive_path = tmp_root.join("#{project.key}-#{SecureRandom.hex(8)}.tgz")

      begin
        h_s3_settings = Basic.get_s3_settings
        s3_client = Basic.connect_s3(s3b, h_s3_settings)
        downloaded = Basic.write_file_from_s3(s3_client, s3b[:key], project, archive_path.to_s)
        unless downloaded && File.exist?(archive_path) && File.size(archive_path).to_i.positive?
          raise "S3 archive download failed for project key=#{project.key}"
        end

        # The subshell's stdout goes to dest; `2>&1` outside it captures pigz/tar stderr.
        # (A trailing `> dest 2>&1` would send the error text into dest, which is then deleted.)
        cmd = [
          '( pigz -p 8 -dc',
          Shellwords.escape(archive_path.to_s),
          '| tar -x -O',
          Shellwords.escape(member),
          '>',
          Shellwords.escape(dest.to_s),
          ') 2>&1'
        ].join(' ')
        stderr = `#{cmd}`
        unless $?.success? && File.exist?(dest) && File.size(dest).to_i.positive?
          FileUtils.rm_f(dest)
          detail = stderr.to_s.strip
          if detail.include?('Not found in archive')
            detail = "#{rel} is not in the project archive (#{detail.lines.first.to_s.strip})"
          elsif detail.empty?
            detail = $?.success? ? 'extracted file is empty' : "exit status #{$?.exitstatus}"
          end
          raise "Failed to extract #{member} from S3 archive for #{project.key}: #{detail}"
        end

        dest.to_s
      ensure
        FileUtils.rm_f(archive_path) if archive_path && File.exist?(archive_path)
      end
    end

    def upload_project_archive_from_snapshot!(project, restored_project_dir:, s3b:)
      archive_file = restored_project_dir.dirname + "#{project.key}.tgz"
      File.delete(archive_file) if File.exist?(archive_file)

      cmd = "tar -cf - -C #{Shellwords.escape(restored_project_dir.dirname.to_s)} #{Shellwords.escape(project.key)} | pigz -9 -p 16 > #{Shellwords.escape(archive_file.to_s)}"
      out = `bash -o pipefail -c #{Shellwords.escape(cmd)} 2>&1`
      raise "Archive rebuild command failed for #{project.key}: #{out.to_s.strip}" unless $?.success?
      verify_local_archive!(project, archive_file)

      local_md5 = file_md5_hex(archive_file)
      s3_obj = Basic.write_file_on_s3(s3b, archive_file.to_s, { key: project.key, md5: local_md5 })
      raise "S3 upload failed for rebuilt archive #{project.key}" unless s3_obj

      h_s3_settings = Basic.get_s3_settings
      verify_client = Basic.connect_s3(s3b, h_s3_settings)
      local_size = File.size(archive_file).to_i
      remote_head = verify_client.head_object(bucket: s3b[:key], key: project.key)
      remote_size = remote_head.content_length.to_i
      raise "S3 and rebuilt archive size mismatch for #{project.key}" unless local_size == remote_size

      remote_md5 = s3_object_md5_hex(verify_client, bucket: s3b[:key], key: project.key)
      raise "S3 and rebuilt archive MD5 mismatch for #{project.key}" unless local_md5 == remote_md5

      { remote_size: remote_size, local_md5: local_md5 }
    ensure
      File.delete(archive_file) if archive_file.present? && File.exist?(archive_file)
    end

    private

    def guided_tour_demo_project_id
      Project.guided_tour_demo_project&.id
    end

    def broadcast_archive_status(project, status, project_archived: nil)
      payload = {
        project_id: project.id,
        archive_status: status
      }
      payload[:project_archived] = project_archived unless project_archived.nil?
      Rails.logger.info("[archive] Broadcasting archive status for project #{project.id} (#{project.key}): #{payload.inspect}")
      ActionCable.server.broadcast("project_#{project.id}", payload)
    end

    def mark_archived_from_s3_if_present!(project, s3b)
      h_s3_settings = Basic.get_s3_settings
      s3_client = Basic.connect_s3(s3b, h_s3_settings)
      remote_head = s3_client.head_object(bucket: s3b[:key], key: project.key)
      remote_size = remote_head.content_length.to_i
      return false unless remote_size.positive?

      project.update_archive_metadata!(archive_status_id: 3, disk_size_archived: remote_size)
      broadcast_archive_status(project, 'archived', project_archived: true)
      Rails.logger.info("[archive] project=#{project.key} local dir missing after interrupted archive; S3 object present size=#{remote_size}, set archive_status_id=3")
      true
    rescue Aws::S3::Errors::NotFound, Aws::S3::Errors::NoSuchKey
      false
    end
  end
end
