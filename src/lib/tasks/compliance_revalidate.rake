# frozen_string_literal: true

require 'json'

# Read-only regression check for the scFAIR validator: re-validates project Loom files and compares
# the outcome with each project's latest stored ComplianceValidation (only pass/fail and counts are
# stored, so individual errors are listed for review rather than diffed).
#
# Unlike ScfairValidationJob, this neither refreshes the Loom attributes before validating nor saves
# a new ComplianceValidation: project files and validation history are left untouched.
namespace :compliance_audit do
  desc 'Re-validate project Loom files (read-only) and compare with the latest stored validation. ' \
       'Env: PROJECT_IDS=1,2 (default: every project with a stored validation), LIMIT=n, ' \
       'MAX_ERRORS=n errors listed per project (default 20), OUT=report.json'
  task revalidate: :environment do
    project_ids = ENV['PROJECT_IDS'].to_s.split(',').map(&:strip).reject(&:empty?).map(&:to_i)
    limit = ENV['LIMIT'].presence&.to_i
    max_errors = (ENV['MAX_ERRORS'].presence || 20).to_i

    latest = ComplianceValidation.select('DISTINCT ON (project_id) *').order(:project_id, validated_at: :desc)
    latest = latest.where(project_id: project_ids) if project_ids.any?
    latest = latest.to_a
    latest = latest.first(limit) if limit
    if latest.empty?
      puts 'No project with a stored validation matches.'
      next
    end

    finder = ScfairValidationJob.new
    report = []
    puts "Re-validating #{latest.size} project(s) (read-only)..."

    latest.each do |stored|
      project = Project.find_by(id: stored.project_id)
      organism = project && Organism.find_by(id: project.organism_id)
      label = "project #{stored.project_id} #{project&.key} (#{organism&.name.presence || 'no organism'})"
      entry = {
        project_id: stored.project_id,
        project_key: project&.key,
        organism: organism&.name,
        stored: {
          passed: stored.passed,
          errors_count: stored.errors_count,
          warnings_count: stored.warnings_count,
          validated_at: stored.validated_at
        }
      }

      loom_path = project && finder.send(:find_project_loom_file, project)
      unless loom_path && File.exist?(loom_path)
        puts "\n== #{label}: SKIPPED (no Loom file on disk)"
        report << entry.merge(skipped: 'no loom file')
        next
      end

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = CompliancePipeline.validate_loom_file_check(
        loom_path,
        logger: Logger.new(nil),
        project_compliance: true,
        remote_db: CompliancePipeline.asap_data_db_name_for_project(project)
      )
      seconds = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(1)

      errors = Array(result.errors).map { |e| { field: (e[:field] || e['field']).to_s, message: (e[:message] || e['message']).to_s } }
      warnings = Array(result.warnings)
      now = { passed: result.valid?, errors_count: errors.size, warnings_count: warnings.size }
      changed = now[:passed] != stored.passed || now[:errors_count] != stored.errors_count ||
                now[:warnings_count] != stored.warnings_count

      flag = if now[:passed] != stored.passed
               now[:passed] ? 'NOW PASSES' : 'NOW FAILS'
             elsif changed
               'COUNTS CHANGED'
             else
               'same'
             end
      puts "\n== #{label} [#{flag}] #{seconds}s"
      puts "   stored #{stored.validated_at.to_date}: passed=#{stored.passed} errors=#{stored.errors_count} warnings=#{stored.warnings_count}"
      puts "   now:              passed=#{now[:passed]} errors=#{now[:errors_count]} warnings=#{now[:warnings_count]}"
      errors.first(max_errors).each { |e| puts "   - #{e[:field]}: #{e[:message].to_s[0, 300]}" }
      puts "   ... #{errors.size - max_errors} more" if errors.size > max_errors

      report << entry.merge(loom_path: loom_path, now: now, flag: flag, seconds: seconds, errors: errors)
    rescue StandardError => e
      puts "\n== #{label}: ERROR #{e.class}: #{e.message}"
      report << entry.merge(exception: "#{e.class}: #{e.message}")
    end

    puts "\nSummary:"
    report.group_by { |r| r[:flag] || (r[:skipped] ? 'skipped' : 'error') }.each do |flag, rows|
      puts "  #{flag}: #{rows.size} (#{rows.map { |r| r[:project_id] }.join(', ')})"
    end

    if ENV['OUT'].present?
      File.write(ENV['OUT'], JSON.pretty_generate(report))
      puts "Report written to #{ENV['OUT']}"
    end
  end
end
