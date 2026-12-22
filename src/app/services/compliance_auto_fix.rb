# frozen_string_literal: true

# Fixes, without a person, what the compliance validation of a project loom reports and ASAP can settle from the data
# itself, through the fix form's write path (ComplianceFixApply):
# - a label column (cell_type, tissue, ... and uns organism) that no longer matches the names of the terms in its
#   *_ontology_term_id column, e.g. after an ontology release renamed a term: rewritten from the IDs (the ground
#   truth), as Scfair::LabelIdPairValidator expects them (term name, ' || '-joined for several terms, the ID itself for
#   a special value such as unknown). An ID ASAP cannot resolve (obsolete, or not in its ontology tables) keeps its
#   label; a column where such an ID carries several labels is left alone.
# - var feature_is_filtered False for genes all-zero in X but not in raw.X (var.cross_field.feature_is_filtered):
#   computed from X and raw.X (ComplianceComputedFixJob), on every loom of the project.
# - var feature_type / feature_chromosome of spike-in features that differ from the schema's "synthetic" / "na"
#   (var.cross_field.feature_type / feature_chromosome): the spike-in rows rewritten (Scfair::SpikeInValues), genes
#   unchanged.
# Previous values are kept as .bkp.N (MetadataRewritePolicyGate "archive"). The loom is validated before and after.
class ComplianceAutoFix
  include ComplianceFixApply

  FEATURE_FILTERED_CHECK = 'var.cross_field.feature_is_filtered'
  PREVIOUS_METADATA_POLICY = 'archive'

  def self.call(project, apply: true, logger: Rails.logger)
    new(project, logger: logger).call(apply: apply)
  end

  def initialize(project, logger: Rails.logger)
    @project = project
    @logger = logger
  end

  # Returns { status:, errors_before:, errors_after:, remaining:, plan: } with status 'no_loom', 'nothing_to_fix',
  # 'planned' (apply: false) or 'fixed'. Raises when a fix fails.
  def call(apply: true)
    loom_path = find_project_loom_path(@project)
    return { status: 'no_loom' } unless loom_path && File.exist?(loom_path)

    before = validate!(loom_path)
    label_fixes = plan_label_fixes(loom_path)
    spike_in_fixes = plan_spike_in_fixes(loom_path, before)
    compute = failed_check?(before, FEATURE_FILTERED_CHECK)
    plan = { labels: label_fixes.transform_values { |f| f[:changes] },
             spike_ins: spike_in_fixes.transform_values { |f| f[:changes] }, feature_is_filtered: compute }
    summary = { errors_before: errors_of(before).size, plan: plan }
    written = label_fixes.merge(spike_in_fixes)
    return summary.merge(status: 'nothing_to_fix', remaining: messages(before)) if written.empty? && !compute
    return summary.merge(status: 'planned', remaining: messages(before)) unless apply

    if written.any?
      result = apply_compliance_fixes(@project, loom_path, written.transform_values { |f| f[:fix] },
                                      previous_metadata_policy: PREVIOUS_METADATA_POLICY)
      raise "fixes not applied: #{result[:message] || result[:status]}" unless result[:status] == 'ok'
      raise "fixes: #{result[:errors].map { |e| e[:message] }.join('; ')}" if result[:errors].any?
    end
    if compute
      done = ComplianceComputedFixJob.perform_now(@project.id, feature_filtered_path, loom_path, 'validate' => false)
      raise 'feature_is_filtered could not be computed from X and raw.X' if done.nil?
    end

    after = validate!(loom_path)
    summary.merge(status: 'fixed', errors_after: errors_of(after).size, remaining: messages(after))
  end

  # { label field path => { fix: fix form entry, changes: [[id, label(s) now, expected], ...] } } for every label
  # column that differs from the names of its IDs.
  def plan_label_fixes(loom_path)
    Scfair::Rules.label_pairs.each_with_object({}) do |(id_field, label_field), out|
      layer = id_field.to_s == 'organism_ontology_term_id' ? :uns : :obs
      id_path = Scfair::Rules.field_path('loom', layer, id_field.to_s)
      label_path = Scfair::Rules.field_path('loom', layer, label_field.to_s)
      planned = layer == :uns ? plan_attr_label(loom_path, id_field, id_path, label_path) : plan_column_label(loom_path, id_field, id_path)
      out[label_path] = planned if planned
    rescue StandardError => e
      @logger.warn("[ComplianceAutoFix] #{@project.key} #{label_field}: not planned: #{e.message}")
    end
  end

  # { var field path => { fix: fix form entry, changes: { value now => spike-in rows } } } for every spike-in field
  # whose check failed and whose spike-in rows hold another value than the schema's.
  def plan_spike_in_fixes(loom_path, report)
    Scfair::SpikeInValues.fields.each_with_object({}) do |field, out|
      next unless failed_check?(report, Scfair::SpikeInValues.check_id(field))

      path = Scfair::Rules.field_path('loom', :var, field)
      expected = Scfair::SpikeInValues.expected(field)
      pairs = H5DataService.unique_value_pairs(loom_path, Scfair::SpikeInValues.biotype_path, path) || []
      wrong = pairs.select { |biotype, value, _n| biotype == Scfair::VarCrossFieldValidator::SPIKE_IN_BIOTYPE && value != expected }
      next if wrong.empty?

      out[path] = { fix: { action: Scfair::SpikeInValues::ACTION },
                    changes: wrong.to_h { |_biotype, value, n| [value, n] } }
    rescue StandardError => e
      @logger.warn("[ComplianceAutoFix] #{@project.key} #{field} spike-ins: not planned: #{e.message}")
    end
  end

  # The label ASAP's validation expects for an ID value, or nil when a term cannot be resolved.
  def expected_label(id_field, value)
    tokens = value.to_s.split(Scfair::Rules.multi_value_delimiter).map(&:strip).reject(&:blank?)
    return nil if tokens.empty?

    specials = Array(Scfair::OntologySemanticRules.allowed_special_values_for(id_field.to_s)).map(&:to_s)
    if Scfair::TissueOntologyValidation.field?(id_field.to_s)
      specials += Array(Scfair::TissueOntologyValidation.primary_cell_culture_special_values).map(&:to_s)
    end
    names = tokens.map do |token|
      next token if specials.include?(token)

      CellOntologyTerm.active_original_by_identifier(token)&.name.to_s.strip.presence
    end
    names.all? ? names.join(Scfair::Rules.multi_value_delimiter) : nil
  end

  private

  def plan_column_label(loom_path, id_field, id_path)
    label_path = Scfair::Rules.field_path('loom', :obs, Scfair::Rules.label_pairs[id_field].to_s)
    pairs = H5DataService.unique_value_pairs(loom_path, id_path, label_path)
    return nil if pairs.nil?

    resolve_map = {}
    changes = []
    pairs.group_by(&:first).each do |id_value, entries|
      labels = entries.map { |e| e[1] }.uniq
      expected = expected_label(id_field, id_value)
      if expected.nil?
        # Unresolvable: keep its label, which needs a single one (the map holds one label per ID).
        return nil unless labels.size == 1

        resolve_map[id_value] = labels.first
      else
        resolve_map[id_value] = expected
        changes << [id_value, labels.join(' / '), expected] unless labels == [expected]
      end
    end
    return nil if changes.empty?

    { fix: { action: 'resolve_paired', source: id_path, resolve_map: resolve_map.to_json }, changes: changes }
  end

  def plan_attr_label(loom_path, id_field, id_path, label_path)
    id_value = H5DataService.read_global_attr_string(loom_path, id_path).to_s.strip
    return nil if id_value.blank?

    label = H5DataService.read_global_attr_string(loom_path, label_path).to_s.strip
    expected = expected_label(id_field, id_value)
    return nil if expected.nil? || expected == label

    { fix: { action: 'set_value', value: expected }, changes: [[id_value, label, expected]] }
  end

  def feature_filtered_path
    ComplianceComputedFixJob.computable_fields.keys.find { |path| path.end_with?('/feature_is_filtered') } ||
      raise('feature_is_filtered is not computable (rules.yaml compute_action)')
  end

  # Validates the loom now (the job the compliance page queues) and returns the saved report.
  def validate!(loom_path)
    ScfairValidationJob.perform_now(@project.id, loom_path: loom_path)
    @project.reload.cxg_validation_result || {}
  end

  def errors_of(report)
    Array(report['errors'] || report[:errors])
  end

  def failed_check?(report, field)
    errors_of(report).any? { |e| (e['field'] || e[:field]).to_s == field }
  end

  def messages(report)
    errors_of(report).map { |e| "#{e['field'] || e[:field]}: #{e['message'] || e[:message]}" }
  end
end
