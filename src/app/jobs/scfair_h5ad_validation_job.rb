# frozen_string_literal: true

# Validates a loom's H5AD export (output.h5ad) against scFAIR once its export run has finished, with the same rule
# set as publication (CompliancePipeline.validate_project_h5ad), and writes the result next to the run's output.json
# (Basic::SCFAIR_H5AD_VALIDATION_FILENAME), where the compliance page reads it.
# Enqueued by SlurmJobMonitorJob when an export of a project that went through compliance succeeds outside
# publication (which validates by itself), and by the compliance page for a ready file not validated yet.
class ScfairH5adValidationJob < ApplicationJob
  queue_as :default

  ERROR_LIMIT = 20

  def perform(run_id)
    run = Run.find_by(id: run_id)
    return unless run && run.status_id.to_i == 3

    attrs = Basic.safe_parse_json(run.attrs_json, {})
    return if attrs['input_loom'].to_s.blank?

    project = run.project
    h5ad_rel = Basic.h5ad_rel_path_for_loom(attrs['input_loom'])
    # A run of the former second export (*.scfair.h5ad) wrote another file.
    return if attrs['output_h5ad_abs'].present? && File.basename(attrs['output_h5ad_abs']) != File.basename(h5ad_rel)
    h5ad_abs = Basic.project_user_dir(project) + h5ad_rel
    return unless h5ad_abs.exist?

    Rails.logger.info("[ScfairH5adValidationJob] project=#{project.key} run=#{run.id} validating #{h5ad_rel}")
    result = CompliancePipeline.validate_project_h5ad(h5ad_abs.to_s, project, logger: Rails.logger)
    errors = Array(result.errors)
    payload = {
      'h5ad' => h5ad_rel,
      'valid' => result.valid?,
      'validated_at' => Time.current.iso8601,
      'errors_count' => errors.size,
      'warnings_count' => Array(result.warnings).size,
      'errors' => errors.first(ERROR_LIMIT).map { |e| format_issue(e) }
    }
    File.write(Basic.run_output_dir(run) + Basic::SCFAIR_H5AD_VALIDATION_FILENAME, JSON.pretty_generate(payload))
    Rails.logger.info(
      "[ScfairH5adValidationJob] project=#{project.key} run=#{run.id} valid=#{payload['valid']} " \
      "errors=#{payload['errors_count']}"
    )
  rescue StandardError => e
    Rails.logger.error("[ScfairH5adValidationJob] run=#{run_id} #{e.class}: #{e.message}")
    Rails.logger.error(e.backtrace.join("\n")) if e.backtrace
  end

  private

  def format_issue(issue)
    return issue.to_s unless issue.is_a?(Hash)

    field = issue[:field] || issue['field']
    message = issue[:message] || issue['message'] || issue.inspect
    field.present? ? "#{field}: #{message}" : message.to_s
  end
end
