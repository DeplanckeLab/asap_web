# frozen_string_literal: true

# Fixes, without a person, the compliance errors of public projects that ASAP can settle from the data
# (ComplianceAutoFix: label columns that no longer match the names of their ontology IDs; feature_is_filtered from X
# and raw.X; the feature_type / feature_chromosome of spike-in rows), then re-exports the H5AD of each matrix loom,
# only when the loom was fixed. Projects: public, v4 or later, that went through compliance (a ComplianceValidation
# row). An archived project is restored from S3 first (after a server-side copy of its archive, <key><BACKUP_SUFFIX>)
# and archived again at the end, also after an error.
#
# Long: run it in its own container, so a website restart does not stop it:
#   docker compose run -d --rm --name asap_autofix website bash -lc \
#     'bin/rake compliance:autofix_public >> log/compliance_autofix_public.log 2>&1'
#
# Options: DRY_RUN=1 (plan only: archived projects are still restored to be read, and archived again),
# LIVE_ONLY=1 (projects not archived), ONLY=<key>, STATE_NAME (state file tmp/<name>_state.json),
# INCLUDE_UNVALIDATED=1 (also the public projects that never went through compliance: their first validation is made
# here), VERSIONS=5,6 (only these version_ids), SKIP_VALIDATED_SINCE=2026-12-21 (not the projects validated at or
# after this time, in the application time zone).
# Resumable: a project marked done in the state file is skipped. Pauses between 01:30 and 02:30 America/New_York,
# when the nightly projects:archive_inactive cron runs.
namespace :compliance do
  desc 'Fix the data-settled compliance errors of public projects, re-export their H5AD (DRY_RUN=1: plan only)'
  task autofix_public: :environment do
    AutofixPublicRun.new.run
  end
end

class AutofixPublicRun
  BACKUP_SUFFIX = '.bak-autofix'
  EXPORT_TIMEOUT = 8.hours
  IDLE_TIMEOUT = 30.minutes
  # ASAP validates every finished export by itself (SlurmJobMonitorJob queues ScfairH5adValidationJob): its result is
  # awaited, and only run here when it has not appeared after this long.
  H5AD_VALIDATION_WAIT = 30.minutes
  POLL_SECONDS = 30
  QUIET_TZ = 'America/New_York'

  def initialize
    @dry_run = ENV['DRY_RUN'] == '1'
    @state_path = Rails.root.join('tmp', "#{ENV['STATE_NAME'].presence || 'compliance_autofix_public'}_state.json")
    @state = File.exist?(@state_path) ? JSON.parse(File.read(@state_path)) : {}
  end

  def run
    projects = selected_projects
    live, archived = projects.partition { |p| p.archive_status_id.to_i == 1 }
    log("#{@dry_run ? '[DRY RUN] ' : ''}#{projects.size} public project(s) " \
        "(#{live.size} live, #{archived.size} archived)#{selection_note}")
    (live + archived.sort_by { |p| p.disk_size_archived.to_i }).each { |project| process(project) }
    log("#{@dry_run ? '[DRY RUN] ' : ''}finished")
  end

  def selected_projects
    scope = Project.where(public: true).where('version_id >= ?', Project::LEGACY_ASAP_OLD_MAX_VERSION_ID + 1)
    scope = scope.where(id: ComplianceValidation.select(:project_id)) unless ENV['INCLUDE_UNVALIDATED'] == '1'
    scope = scope.where(version_id: versions) if versions.any?
    if (since = validated_since)
      scope = scope.where.not(id: ComplianceValidation.where('validated_at >= ?', since).select(:project_id))
    end
    scope = scope.where(key: ENV['ONLY']) if ENV['ONLY'].present?
    scope = scope.where(archive_status_id: 1) if ENV['LIVE_ONLY'] == '1'
    scope.order(:id).to_a
  end

  private

  def versions
    ENV['VERSIONS'].to_s.split(',').map(&:strip).reject(&:empty?).map { |v| Integer(v) }
  end

  def validated_since
    raw = ENV['SKIP_VALIDATED_SINCE'].presence or return nil
    Time.zone.parse(raw) or raise ArgumentError, "SKIP_VALIDATED_SINCE: cannot read a time in #{raw.inspect}"
  end

  def selection_note
    notes = []
    notes << (ENV['INCLUDE_UNVALIDATED'] == '1' ? 'validated or not' : 'through compliance')
    notes << "v#{versions.join(',')}" if versions.any?
    notes << "not validated since #{validated_since}" if validated_since
    notes << 'live only' if ENV['LIVE_ONLY'] == '1'
    notes << "only #{ENV['ONLY']}" if ENV['ONLY'].present?
    " [#{notes.join('; ')}]"
  end

  def process(project)
    key = project.key
    if @state.dig(key, 'done')
      log("#{key}: done in an earlier run (#{@state[key]['summary']}), skipped")
      return
    end
    wait_out_nightly_archiver!
    project.reload
    unless [1, 3].include?(project.archive_status_id.to_i)
      log("#{key}: archiving or restoring now (status #{project.archive_status_id}), skipped")
      return
    end
    was_archived = project.archive_status_id.to_i == 3
    log("#{key} (ASAP#{project.public_id}, v#{project.version_id}): #{was_archived ? 'archived' : 'live'}")
    summary = []
    begin
      if was_archived
        s3_backup!(project)
        ok = Basic.unarchive(key)
        project.reload
        raise "restore failed (archive_status #{project.archive_status_id})" unless ok && project.archive_status_id.to_i == 1

        log('  restored')
      end

      result = ComplianceAutoFix.call(project, apply: !@dry_run, logger: Rails.logger)
      summary << result[:status]
      log_result(result)
      if result[:status] == 'fixed'
        Basic.project_matrix_loom_rels(project).each { |loom_rel| summary << "#{loom_rel}=#{reexport!(project, loom_rel)}" }
      end
    rescue StandardError => e
      log("  ERROR #{e.class}: #{e.message}")
      Rails.logger.error(e.backtrace.first(15).join("\n")) if e.backtrace
      summary << "error=#{e.class}: #{e.message[0, 200]}"
    ensure
      summary << "archive=#{archive_again!(project)}" if was_archived
    end
    @state[key] = { 'done' => true, 'summary' => summary.join(' '), 'at' => Time.now.utc.iso8601 }
    File.write(@state_path, JSON.pretty_generate(@state)) unless @dry_run
  end

  def log_result(result)
    log("  #{result[:status]}: #{result[:errors_before]} error(s) before" +
        (result[:errors_after] ? ", #{result[:errors_after]} after" : ''))
    Array(result.dig(:plan, :labels)).each do |path, changes|
      changes.each { |id, now, expected| log("    #{path}: #{id} '#{now}' -> '#{expected}'") }
    end
    Array(result.dig(:plan, :spike_ins)).each do |path, changes|
      expected = Scfair::SpikeInValues.expected(path)
      changes.each { |now, n| log("    #{path}: #{n} spike-in row(s) '#{now}' -> '#{expected}'") }
    end
    log('    feature_is_filtered: computed from X and raw.X') if result.dig(:plan, :feature_is_filtered)
    Array(result[:remaining]).first(10).each { |m| log("    remaining: #{m.to_s[0, 300]}") }
  end

  # Exports the loom again (its fixed metadata make the H5AD stale), waits, then reads the validation ASAP makes of the
  # new file.
  def reexport!(project, loom_rel)
    result = Basic.find_or_start_h5ad_export(Rails.logger, project, loom_rel, project.user_id, default_policy: true)
    run = result[:run]
    unless run
      log("  #{loom_rel}: export not started: #{result[:error]}")
      return :not_started
    end
    log("  #{loom_rel}: export run #{run.id} (#{result[:h5ad_status]})")
    deadline = Time.current + EXPORT_TIMEOUT
    until [3, 4, 5].include?(run.reload.status_id.to_i)
      if Time.current > deadline
        log("  #{loom_rel}: run #{run.id} not finished after #{EXPORT_TIMEOUT / 3600} h; left as it is")
        return :timeout
      end
      sleep POLL_SECONDS
    end
    unless run.status_id.to_i == 3
      log("  #{loom_rel}: run #{run.id} failed: #{run.error.to_s[0, 300]}")
      return :failed
    end
    validation = h5ad_validation(run)
    log("  #{loom_rel}: exported; H5AD #{validation.nil? ? 'not validated' : (validation['valid'] ? 'valid' : "#{validation['errors_count']} error(s)")}")
    :exported
  end

  # The result of the H5AD validation queued when the export finished; run here only when it does not come.
  def h5ad_validation(run)
    deadline = Time.current + H5AD_VALIDATION_WAIT
    until (validation = Basic.scfair_h5ad_validation(run))
      if Time.current > deadline
        log("  run #{run.id}: no H5AD validation after #{H5AD_VALIDATION_WAIT / 60} min: validating here")
        ScfairH5adValidationJob.perform_now(run.id)
        return Basic.scfair_h5ad_validation(run)
      end
      sleep POLL_SECONDS
    end
    validation
  end

  def archive_again!(project)
    project.reload
    return :not_restored unless project.archive_status_id.to_i == 1

    wait_out_nightly_archiver!
    log('  runs or validation still going after 30 min: archiving anyway') unless wait_until_idle(project)
    result = ProjectS3Archive.archive!(project.reload)
    log("  archived again: #{result}")
    result
  rescue StandardError => e
    log("  ARCHIVE FAILED #{e.class}: #{e.message} (the project stays restored)")
    :archive_failed
  end

  def wait_until_idle(project)
    deadline = Time.current + IDLE_TIMEOUT
    loop do
      project.reload
      return true if !project.being_validated && Run.where(project_id: project.id, status_id: [1, 2, 6]).none?
      return false if Time.current > deadline

      sleep POLL_SECONDS
    end
  end

  def s3_backup!(project)
    s3b = ProjectS3Archive.bucket_config
    client = Basic.connect_s3(s3b, Basic.get_s3_settings)
    bucket = s3b[:key]
    backup_key = "#{project.key}#{BACKUP_SUFFIX}"
    begin
      client.head_object(bucket: bucket, key: backup_key)
      log("  S3 backup #{backup_key} already exists")
      return
    rescue Aws::S3::Errors::NotFound, Aws::S3::Errors::NoSuchKey
      nil
    end
    return log("  [dry-run] no S3 backup (nothing is changed)") if @dry_run

    size = client.head_object(bucket: bucket, key: project.key).content_length.to_i
    # Over 5 GiB S3 needs a multipart copy (content_length spares it a HEAD); a plain copy takes no such option.
    options = size > 5 * 1024**3 ? { multipart_copy: true, content_length: size } : {}
    Aws::S3::Object.new(bucket, project.key, client: client).copy_to({ bucket: bucket, key: backup_key }, options)
    copied = client.head_object(bucket: bucket, key: backup_key).content_length.to_i
    raise "S3 backup size mismatch for #{project.key}: #{copied} != #{size}" unless copied == size

    log("  S3 backup #{backup_key} made (#{(size / 1e9).round(2)} GB)")
  end

  def wait_out_nightly_archiver!
    loop do
      now = Time.now.in_time_zone(QUIET_TZ)
      start = now.change(hour: 1, min: 30)
      stop = now.change(hour: 2, min: 30)
      break unless now >= start && now < stop

      log("quiet window (nightly archiver): sleeping until #{stop}")
      sleep [stop - now, 60].max
    end
  end

  def log(msg)
    puts "[#{Time.now.utc.iso8601}] #{msg}"
    $stdout.flush
  end
end
