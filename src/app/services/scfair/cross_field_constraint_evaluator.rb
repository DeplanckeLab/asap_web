# frozen_string_literal: true

module Scfair
  class CrossFieldConstraintEvaluator
    include ScfairSchemaRules

    # Violating value combinations reported per rule; the rest are summarized as a count.
    VIOLATION_EXAMPLES_PER_RULE = 3

    def initialize(field_values:, format:)
      @field_values = field_values || {}
      @format = format
      @validation = Rules.cross_field_validation
    end

    def call
      @resolver = OntologyLineageResolver.new
      prefix = @format == 'h5ad' ? 'obs/' : '/col_attrs/'
      organism_key = @format == 'h5ad' ? 'uns/organism_ontology_term_id' : '/attrs/organism_ontology_term_id'
      organism = first(@field_values[organism_key])
      tissue_types = Array(@field_values["#{prefix}tissue_type"]).map(&:to_s).reject(&:blank?).uniq

      # Each rule is evaluated on the values of the same cell: one context per distinct tuple.
      violations = cross_field_contexts(prefix).flat_map do |context|
        check_cross_field_constraints(format: @format, organism_tax_id: organism, **context)
      end
      violations = limit_violations(violations)

      errors = []
      warnings = []
      rule_checks = []
      Array(violations).each do |v|
        rule = Rules.cross_field_rule_by_key(v[:rule_key])
        field = rule ? rule[:field] : "cross-field.#{v[:field]}"
        item = { field: field, message: v[:message] }
        v[:severity] == :error ? errors << item : warnings << item
      end

      violated_keys = Array(violations).map { |v| v[:rule_key].to_s }
      cf1 = Rules.cross_field_rule_by_key('CF-1')
      add_rule_check(
        rule_checks,
        cf1[:id],
        violated_keys.include?('CF-1'),
        Rules.cross_field_rule_message_for_key('CF-1', :pass)
      )
      add_cell_line_checks(rule_checks, cell_line: tissue_types.include?('cell line'), violated_keys: violated_keys)

      donor_bad = donor_na_outside_cell_line?(prefix)
      rule_checks << {
        field: Rules.cross_field_rule_field('CF-3'),
        status: donor_bad ? 'failed' : 'passed',
        message: Rules.cross_field_rule_message_for_key('CF-3', donor_bad ? :fail : :pass)
      }

      cf4 = Rules.cross_field_rule_by_key('CF-4')
      organoid_bad = violated_keys.include?('CF-4')
      organoid = tissue_types.include?('organoid')
      rule_checks << {
        field: Rules.cross_field_rule_field('CF-4'),
        status: organoid ? (organoid_bad ? 'failed' : 'passed') : 'skipped',
        message: organoid ? Rules.cross_field_rule_message_for_key('CF-4', organoid_bad ? :fail : :pass) : Rules.cross_field_not_applicable_message
      }

      # CF-5: a Visium spot-based or bead-based assay requires a single assay value; datasets of
      # other spatial assays may hold several.
      assays = SpatialAssayHelper.assay_terms(@field_values, @format)
      families = assays.to_h { |term| [term, SpatialAssayHelper.spatial_family(term, resolver: @resolver)] }
      single_assay_family = families.values.any? { |family| SpatialAssayHelper.visium_or_bead_based_family?(family) }
      mixed_spatial = single_assay_family && assays.size > 1
      rule_checks << {
        field: Rules.cross_field_rule_field('CF-5'),
        status: mixed_spatial ? 'failed' : (single_assay_family ? 'passed' : 'skipped'),
        message: single_assay_family ? Rules.cross_field_rule_message_for_key('CF-5', mixed_spatial ? :fail : :pass) : Rules.cross_field_not_applicable_message
      }

      # CF-6 (Visium spot-based and bead-based only): is_single False requires is_primary_data
      # False. Extract writes booleans as "True"/"False" (Python), "TRUE" (R) or 1/0 (Loom); every
      # cell must be False, so any truthy distinct value violates CF-6.
      is_primary_values = Array(@field_values["#{prefix}is_primary_data"])
      is_single_present = single_assay_family && SpatialAssayHelper.present_values?(
        @field_values[SpatialAssayHelper.spatial_is_single_key(@format)]
      )
      is_single_false = is_single_present && !SpatialAssayHelper.spatial_is_single?(@field_values, @format)
      cf6_bad = is_single_false && is_primary_values.any? { |value| SpatialAssayHelper.truthy?(value) }
      rule_checks << {
        field: Rules.cross_field_rule_field('CF-6'),
        status: is_single_present ? (cf6_bad ? 'failed' : 'passed') : 'skipped',
        message: is_single_present ? Rules.cross_field_rule_message_for_key('CF-6', cf6_bad ? :fail : :pass) : Rules.cross_field_not_applicable_message
      }

      append_rule_result(rule_checks, errors, cf12_spatial_assay_mix(families))
      rule_checks << cf8_visium_in_tissue_check(prefix, assays)
      rule_checks << cf9_spatial_metadata_presence_check
      append_rule_result(rule_checks, errors, cf10_na_outside_cell_line(prefix, organism, tissue_types), warnings: warnings)
      append_rule_result(rule_checks, errors, cf11_cell_type_na(prefix, tissue_types))

      { errors: errors, warnings: warnings, valid_checks: rule_checks }
    end

    private

    def first(v)
      Array(v).first.to_s
    end

    def combinations?
      @field_values.key?(ObsCombinations::KEY) || @field_values.key?(ObsCombinations::KEY.to_sym)
    end

    # Inputs for check_cross_field_constraints, one hash per distinct per-cell tuple of the
    # columns a rule needs. Extracts without combinations (older files, stored reports) fall
    # back to a single context built from the first distinct value of each column.
    def cross_field_contexts(prefix)
      return [legacy_context(prefix)] unless combinations?

      contexts = []
      Array(ObsCombinations.rows(@field_values, 'assay_suspension')).each do |row|
        contexts << { assay_term_id: row['assay_ontology_term_id'], suspension_type: row['suspension_type'] }
      end
      Array(ObsCombinations.rows(@field_values, 'donor_context')).each do |row|
        contexts << {
          tissue_type: row['tissue_type'],
          ethnicity_term_id: row['self_reported_ethnicity_ontology_term_id'],
          sex_term_id: row['sex_ontology_term_id'],
          dev_stage_term_id: row['development_stage_ontology_term_id'],
          donor_id_val: row['donor_id']
        }
      end
      Array(ObsCombinations.rows(@field_values, 'tissue_context')).each do |row|
        Rules.split_multi_value(row['tissue_ontology_term_id']).each do |tissue|
          contexts << { tissue_type: row['tissue_type'], tissue_term_id: tissue }
        end
      end
      contexts.uniq
    end

    def legacy_context(prefix)
      {
        assay_term_id: first(@field_values["#{prefix}assay_ontology_term_id"]),
        tissue_type: first(@field_values["#{prefix}tissue_type"]),
        suspension_type: first(@field_values["#{prefix}suspension_type"]),
        ethnicity_term_id: first(@field_values["#{prefix}self_reported_ethnicity_ontology_term_id"]),
        sex_term_id: first(@field_values["#{prefix}sex_ontology_term_id"]),
        dev_stage_term_id: first(@field_values["#{prefix}development_stage_ontology_term_id"]),
        donor_id_val: first(@field_values["#{prefix}donor_id"]),
        tissue_term_id: first(@field_values["#{prefix}tissue_ontology_term_id"])
      }
    end

    # Keeps the first few distinct violations per rule and summarizes the rest.
    def limit_violations(violations)
      violations.uniq { |v| [v[:rule_key], v[:message]] }.group_by { |v| v[:rule_key] }.flat_map do |_key, list|
        kept = list.first(VIOLATION_EXAMPLES_PER_RULE)
        extra = list.size - kept.size
        next kept unless extra.positive?

        kept + [kept.last.merge(message: "#{extra} more cell value combination#{'s' if extra > 1} violate this rule")]
      end
    end

    # CF-3: donor_id may be "na" only for cell lines, checked per cell when possible.
    def donor_na_outside_cell_line?(prefix)
      rows = ObsCombinations.rows_with(@field_values, 'donor_context', 'tissue_type', 'donor_id')
      return rows.any? { |row| row['donor_id'] == 'na' && row['tissue_type'] != 'cell line' } if rows

      first(@field_values["#{prefix}tissue_type"]) != 'cell line' && first(@field_values["#{prefix}donor_id"]) == 'na'
    end

    def add_cell_line_checks(rule_checks, cell_line:, violated_keys:)
      Rules.cross_field_cell_line_checks.each do |rule|
        field = Rules.cross_field_rule_field(rule[:key])

        unless cell_line
          rule_checks << {
            field: field,
            status: 'skipped',
            message: Rules.cross_field_skip_not_cell_line_message(detail: rule[:skip_detail])
          }
          next
        end

        failed = violated_keys.include?(rule[:key].to_s)
        rule_checks << {
          field: field,
          status: failed ? 'failed' : 'passed',
          message: failed ? rule[:fail].to_s : rule[:pass].to_s
        }
      end
    end

    def add_rule_check(out, id, failed, message)
      out << {
        field: "cross-field.#{id}",
        status: failed ? 'failed' : 'passed',
        message: message
      }
    end

    def cf9_spatial_metadata_presence_check
      spatial_assay = SpatialAssayHelper.any_spatial_assay?(@field_values, @format, resolver: @resolver)
      metadata_present = SpatialAssayHelper.spatial_metadata_present?(@field_values, @format)
      spatial_root = @format == 'h5ad' ? 'uns/spatial' : '/attrs/spatial'
      field = Rules.cross_field_rule_field(Rules::CF9_RULE_KEY)

      unless spatial_assay || metadata_present
        return { field: field, status: 'skipped', message: Rules.cross_field_not_applicable_message }
      end

      if metadata_present && !spatial_assay
        return {
          field: field,
          status: 'failed',
          message: Rules.cross_field_cf9_message('fail_metadata_without_spatial_assay', spatial_root: spatial_root)
        }
      end

      if spatial_assay && !metadata_present
        return {
          field: field,
          status: 'failed',
          message: Rules.cross_field_cf9_message('fail_missing_metadata', spatial_root: spatial_root)
        }
      end

      {
        field: field,
        status: 'passed',
        message: Rules.cross_field_cf9_message('pass')
      }
    end

    def cf8_visium_in_tissue_check(prefix, assays)
      field = Rules.cross_field_rule_field(Rules::CF8_RULE_KEY)
      visium = assays.any? { |term| SpatialAssayHelper.visium_assay?(term, resolver: @resolver) }
      unless visium
        return {
          field: field,
          status: 'skipped',
          message: Rules.cross_field_cf8_message('skipped_not_visium')
        }
      end

      unless SpatialAssayHelper.spatial_is_single?(@field_values, @format)
        return {
          field: field,
          status: 'skipped',
          message: Rules.cross_field_cf8_message('skipped_not_single')
        }
      end

      spots = ObsCombinations.rows_with(@field_values, 'spatial_spots', 'in_tissue', 'cell_type_ontology_term_id')
      return cf8_from_spots(field, spots) if spots

      in_tissue_vals = Array(@field_values["#{prefix}in_tissue"]).map(&:to_s).uniq
      cell_type_vals = Array(@field_values["#{prefix}cell_type_ontology_term_id"]).map(&:to_s).uniq

      if in_tissue_vals.blank?
        return {
          field: field,
          status: 'skipped',
          message: Rules.cross_field_cf8_message('skipped_no_in_tissue')
        }
      end

      unless in_tissue_vals.include?('0')
        return {
          field: field,
          status: 'passed',
          message: Rules.cross_field_cf8_message('pass')
        }
      end

      if in_tissue_vals != ['0']
        return {
          field: field,
          status: 'skipped',
          message: Rules.cross_field_cf8_message('skipped_mixed_in_tissue')
        }
      end

      cf8_bad = cell_type_vals.any? { |value| value != 'unknown' }
      {
        field: field,
        status: cf8_bad ? 'failed' : 'passed',
        message: Rules.cross_field_cf8_message(cf8_bad ? 'fail' : 'pass')
      }
    end
  
    # A rule result is { check:, issues: [], warning_issues: [] }: issues become error items (with
    # examples), so the failed check is not promoted again with its generic message; warning_issues
    # become warning items the same way.
    def append_rule_result(rule_checks, errors, result, warnings: nil)
      rule_checks << result[:check]
      field = result[:check][:field]
      append_rule_issues(errors, field, result[:issues])
      append_rule_issues(warnings, field, Array(result[:warning_issues])) if warnings
    end

    def append_rule_issues(items, field, issues)
      issues.first(VIOLATION_EXAMPLES_PER_RULE).each { |issue| items << { field: field, message: issue } }
      extra = issues.size - VIOLATION_EXAMPLES_PER_RULE
      items << { field: field, message: "#{extra} more cell value combination#{'s' if extra > 1} violate this rule" } if extra.positive?
    end

    def rule_result(key, issues, applicable: true, warning_issues: [])
      field = Rules.cross_field_rule_field(key)
      issues = [] unless applicable
      warning_issues = [] unless applicable
      check = if !applicable
                { field: field, status: 'skipped', message: Rules.cross_field_not_applicable_message }
              elsif issues.any?
                { field: field, status: 'failed', message: Rules.cross_field_rule_message_for_key(key, :fail) }
              elsif warning_issues.any?
                { field: field, status: 'warning', message: Rules.cross_field_rule_message_for_key(key, :warning) }
              else
                { field: field, status: 'passed', message: Rules.cross_field_rule_message_for_key(key, :pass) }
              end
      { check: check, issues: issues, warning_issues: warning_issues }
    end

    # CF-10: development stage may be "na" only on cell line cells (error). Sex "na" outside cell
    # lines is valid for an organism without an applicable sex phenotype (schema.md: "This applies
    # to any organism"), which the validator cannot know: it passes for the clades the schema names
    # (Viridiplantae, Porifera, Ctenophora) and is a warning for any other organism.
    def cf10_na_outside_cell_line(prefix, organism, tissue_types)
      sex_na_allowed = Rules.sex_na_allowed_organism?(organism)
      fields = { 'development_stage_ontology_term_id' => :error, 'sex_ontology_term_id' => (sex_na_allowed ? nil : :warning) }
      rows = ObsCombinations.rows_with(@field_values, 'donor_context', 'tissue_type')
      found = { error: [], warning: [] }

      fields.each do |field, severity|
        next unless severity

        allowed_text = severity == :error ? 'is only allowed for cell lines' : 'outside cell lines is only valid for an organism with no applicable sex phenotype'
        if rows && ObsCombinations.columns(@field_values, 'donor_context').include?(field)
          bad = rows.select { |row| row[field] == 'na' && row['tissue_type'] != 'cell line' }
          bad.map { |row| row['tissue_type'] }.uniq.each do |tissue_type|
            found[severity] << "#{field} is \"na\" for cells with tissue_type \"#{tissue_type}\"; \"na\" #{allowed_text}"
          end
        elsif !rows && !tissue_types.include?('cell line') && Array(@field_values["#{prefix}#{field}"]).include?('na')
          # Older extracts: only a dataset without any cell line can be judged.
          note = severity == :warning ? "; \"na\" #{allowed_text}" : ''
          found[severity] << "#{field} is \"na\" but no observation has tissue_type \"cell line\"#{note}"
        end
      end

      applicable = tissue_types.any? || rows.present?
      rule_result('CF-10', found[:error], applicable: applicable, warning_issues: found[:warning])
    end

    # CF-11: cell type "na" only on cell line cells, and then on all of them.
    def cf11_cell_type_na(prefix, tissue_types)
      field = 'cell_type_ontology_term_id'
      rows = ObsCombinations.rows_with(@field_values, 'tissue_context', 'tissue_type', field)
      issues = []

      if rows
        outside = rows.select { |row| row[field] == 'na' && row['tissue_type'] != 'cell line' }
        outside.map { |row| row['tissue_type'] }.uniq.each do |tissue_type|
          issues << "#{field} is \"na\" for cells with tissue_type \"#{tissue_type}\"; \"na\" is only allowed for cell lines"
        end
        cell_lines = rows.select { |row| row['tissue_type'] == 'cell line' }
        na_lines, typed_lines = cell_lines.partition { |row| row[field] == 'na' }
        if na_lines.any? && typed_lines.any?
          examples = typed_lines.map { |row| row[field] }.uniq.first(VIOLATION_EXAMPLES_PER_RULE).join(', ')
          issues << "#{field} is \"na\" for some cell line observations but not others (found: #{examples}); use \"na\" for all cell line observations or none"
        end
      elsif !tissue_types.include?('cell line') && Array(@field_values["#{prefix}#{field}"]).include?('na')
        issues << "#{field} is \"na\" but no observation has tissue_type \"cell line\""
      end

      applicable = tissue_types.any? || rows.present?
      rule_result('CF-11', issues, applicable: applicable)
    end

    # CF-12 (schema.md assay_ontology_term_id, schema_spatial.md Scope): "If any value of assay_ontology_term_id
    # is a spatial assay ..., then every value MUST be a spatial assay". families maps each assay value to its
    # spatial family, nil for a non-spatial assay.
    def cf12_spatial_assay_mix(families)
      spatial, other = families.keys.partition { |term| families[term].present? }
      issues = []
      if spatial.any? && other.any?
        issues << Rules.cross_field_rule_message_for_key(
          'CF-12', :issue,
          spatial: spatial.first(VIOLATION_EXAMPLES_PER_RULE).join(', '),
          other: other.first(VIOLATION_EXAMPLES_PER_RULE).join(', ')
        )
      end
      rule_result('CF-12', issues, applicable: spatial.any?)
    end

    # CF-8 per spot: every out-of-tissue spot (in_tissue 0) must have cell type "unknown".
    def cf8_from_spots(field, spots)
      out_of_tissue = spots.select { |row| zero_value?(row['in_tissue']) }
      if out_of_tissue.empty?
        return { field: field, status: 'passed', message: Rules.cross_field_cf8_message('pass') }
      end

      bad = out_of_tissue.reject { |row| row['cell_type_ontology_term_id'] == 'unknown' }
      { field: field, status: bad.any? ? 'failed' : 'passed', message: Rules.cross_field_cf8_message(bad.any? ? 'fail' : 'pass') }
    end

    def zero_value?(value)
      value.to_s.strip.match?(/\A0+(\.0+)?\z/)
    end
  end
end
