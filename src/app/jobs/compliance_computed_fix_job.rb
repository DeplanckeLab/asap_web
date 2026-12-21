# frozen_string_literal: true

# A compliance fix whose values ASAP computes from the data (fix form "Compute from X and raw.X"; rules.yaml
# fix_form.field_groups[].compute_action): var feature_is_filtered from the all-zero genes of X and raw.X. Reading the
# matrices takes minutes for a large dataset, so ComplianceController#apply_project_fix queues this job (after the
# other fixes of the form, applied in the request) instead of starting the validation itself.
#
# Each loom of the project (the validated one first, then its cell- or gene-filtered variants) is computed from its
# own matrices: their all-zero genes differ, and each is exported to H5AD. The previous column is kept as .bkp.N when
# an Annot exists, as for the other fixes (ComplianceFixAnnotChanges). The validation runs at the end; a failure on
# the validated loom stops the job without any Annot change, a failure on a variant is reported and skipped.
class ComplianceComputedFixJob < ApplicationJob
  include ComplianceFixAnnotChanges

  queue_as :default

  ACTION = 'compute_from_matrices'

  # { term_path => field group id } of the field groups computed from_matrices (rules.yaml compute_action).
  def self.computable_fields
    Scfair::Rules.fix_form_field_group_definitions
                 .select { |entry| entry[:compute_action] == 'from_matrices' }
                 .to_h { |entry| [Scfair::Rules.field_path('loom', entry[:layer], entry[:term_field]), entry[:id]] }
  end

  # options 'validate' => false: no validation queued at the end (ComplianceAutoFix validates by itself).
  # Returns { loom path => summary } of the files computed, or nil when the validated loom failed.
  def perform(project_id, field_path, main_loom_path, options = {})
    validate = options.to_h.stringify_keys.fetch('validate', true)
    @project = Project.find_by(id: project_id)
    return unless @project

    group_id = self.class.computable_fields[field_path]
    raise ArgumentError, "#{field_path} is not computed from the matrices" unless group_id

    @project.update_column(:being_validated, true) unless @project.being_validated
    label = field_path.split('/').last
    looms = [main_loom_path] + (find_project_loom_files(@project) - [main_loom_path]).reject do |path|
      File.realpath(path) == File.realpath(main_loom_path)
    end

    current_annot = @project.annots.find_by(name: field_path, latest_version: true)
    archive_path = current_annot ? MetadataCollisionBackupNaming.next_path(@project, field_path) : nil

    summaries = {}
    failures = []
    looms.each_with_index do |loom, index|
      broadcast('applying', "Computing #{label} from X and raw.X (#{loom_label(loom)}, file #{index + 1} of #{looms.size}): " \
                            'reading the matrices can take several minutes...')
      summaries[loom] = Scfair::FeatureFilteredFixRunner.call(loom, field: field_path, archive_to: archive_path)
    rescue StandardError => e
      # The validated loom: nothing recorded. A variant (the validated loom is written already): reported, skipped.
      raise if index.zero?

      Rails.logger.error("[ComplianceComputedFixJob] #{loom}: #{e.message}")
      failures << "#{loom_label(loom)}: #{e.message}"
    end

    main = summaries.fetch(main_loom_path)
    record_annot(field_path, main_loom_path, main, current_annot, archive_path)
    ComplianceMapping.create!(project_id: @project.id, compliance_schema_id: @project.compliance_schemas.first&.id,
                              field_group_id: group_id, target_path: field_path, action_type: ACTION,
                              applied_at: Time.current)

    message = "#{label}: #{change_text(main)}"
    message += " (#{summaries.size} of #{looms.size} files; failed: #{failures.join('; ')})" if failures.any?
    broadcast('applying', "#{message}. Running validation...")
    Rails.logger.info("[ComplianceComputedFixJob] Project##{@project.id} #{message}")
    ScfairValidationJob.perform_later(@project.id) if validate
    summaries
  rescue StandardError => e
    Rails.logger.error("[ComplianceComputedFixJob] Project##{project_id}: #{e.class}: #{e.message}")
    Rails.logger.error(e.backtrace.first(20).join("\n")) if e.backtrace
    if @project
      @project.update_column(:being_validated, false)
      broadcast('failed', "Could not compute #{field_path.to_s.split('/').last}: #{e.message}")
    end
    nil
  end

  private

  # The Annot of the validated loom, as ComplianceController#apply_db_changes_for_field records a written field.
  def record_annot(field_path, loom_path, summary, current_annot, archive_path)
    categories = summary['categories'] || {}
    cats = { categories_json: categories.to_json, list_cat_json: categories.keys.sort.to_json,
             nber_cats: categories.size }
    change = { field_path: field_path, action: ACTION, current_annot: current_annot, archive_path: archive_path,
               next_version: current_annot ? (current_annot.version_nber || 0) + 1 : 1, skip_versioning: false }
    relative_path = loom_path.sub(%r{\A.*/#{@project.user_id}/#{@project.key}/}, '')
    apply_db_changes_for_field(@project, relative_path, change, { field_path => cats })
  end

  def change_text(summary)
    set_true = summary['n_set_true'].to_i
    set_false = summary['n_set_false'].to_i
    return "already matches X and raw.X (#{summary['n_true']} of #{summary['n_genes']} genes True)" if set_true + set_false == 0 && summary['field_present']

    parts = []
    parts << "#{set_true} #{set_true == 1 ? 'gene' : 'genes'} set True" if set_true.positive?
    parts << "#{set_false} set False" if set_false.positive?
    parts << 'no raw.X: every gene False' if summary['raw_x_path'].blank?
    "#{parts.join(', ').presence || 'written'} (#{summary['n_true']} of #{summary['n_genes']} genes True)"
  end

  def loom_label(path)
    path.to_s.sub(%r{\A.*/#{@project.user_id}/#{@project.key}/}, '')
  end

  def broadcast(status, message)
    payload = { project_id: @project.id, status: status, stage: 'computed_fix', message: message,
                timestamp: Time.current.iso8601 }
    ActionCable.server.broadcast("compliance_#{@project.id}", payload)
    ActionCable.server.broadcast("project_#{@project.id}", payload)
  end
end
