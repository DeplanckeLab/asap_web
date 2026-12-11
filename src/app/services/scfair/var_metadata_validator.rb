# frozen_string_literal: true

module Scfair
  # Validates required var (gene) metadata columns and basic value constraints. For an unpaired scATAC-seq
  # dataset the var holds ATAC features: the ATAC columns and feature_biotype values apply instead
  # (schema_atac.md "var for ATAC features"), and the gene value rules are not applied.
  class VarMetadataValidator
    CHECK_PREFIX = 'var.required'

    BOOL_VALUES = %w[true false True False].freeze

    # atac_features: true for mod['atac'].var of a .h5mu file (MultiomeStructureValidator); nil decides from the assays.
    # values_only: the value checks without the presence checks (raw.var values, RawVarValueValidator).
    def initialize(field_values:, format:, atac_features: nil, values_only: false)
      @field_values = field_values || {}
      @format = format.to_s
      @values_only = values_only
      @atac = atac_features.nil? ? AssayProjectTypeHelper.atac_feature_var?(@field_values, @format) : atac_features
      atac_rules = Rules.atac_extension_rules
      @required_fields = @atac ? atac_rules[:var_required_fields] : Rules.required_var_fields
      @biotype_values = @atac ? atac_rules[:var_feature_biotype_values] : Rules.enum_field_values('feature_biotype')
      @reference_policy = FeatureReferenceTaxonPolicy.new
    end

    def call
      errors = []
      valid_checks = []

      var_columns = column_names_for('var')
      if var_columns.empty?
        skip_message = 'Variable column list not available; check skipped'
        @required_fields.each do |field_name|
          valid_checks << { field: var_path(field_name), status: 'skipped', message: skip_message }
        end
        return { errors: errors, valid_checks: valid_checks }
      end

      validate_presence(errors, valid_checks, var_columns) unless @values_only
      validate_values(errors, valid_checks, var_columns)

      { errors: errors, valid_checks: valid_checks }
    end

    private

    def validate_presence(errors, valid_checks, var_columns)
      @required_fields.each do |field_name|
        field = var_path(field_name)
        if var_columns.include?(field_name)
          valid_checks << Scfair::CheckResult.presence(field: field, format: @format, status: 'passed', code: 'found')
        else
          entry = Scfair::CheckResult.presence(field: field, format: @format, status: 'failed', code: 'missing')
          errors << entry
          valid_checks << entry.merge(status: 'failed')
        end
      end
    end

    def validate_values(errors, valid_checks, var_columns)
      validate_biotype_values(errors, valid_checks, var_columns)
      validate_bool_values(errors, valid_checks, 'feature_is_filtered', var_columns)
      if @atac
        # feature_chromosome = the CHROM part of the index: var.cross_field.atac.feature_chromosome
        validate_non_empty_values(errors, valid_checks, 'feature_chromosome', var_columns)
        return
      end

      validate_length_values(errors, valid_checks, var_columns)
      validate_reference_values(errors, valid_checks, var_columns)
      # feature_name, feature_type and feature_chromosome per feature: var.cross_field (gene annotation, spike-ins)
      %w[feature_name feature_type feature_chromosome].each do |field_name|
        validate_non_empty_values(errors, valid_checks, field_name, var_columns)
      end
    end

    def validate_biotype_values(errors, valid_checks, var_columns)
      field_name = 'feature_biotype'
      return unless var_columns.include?(field_name)

      field = var_path(field_name)
      values = values_for_var(field_name)
      invalid = values.reject { |value| @biotype_values.include?(value) }
      if invalid.any?
        message = "feature_biotype must be one of: #{@biotype_values.join(', ')} (found: #{invalid.first(3).join(', ')})"
        record_value_failure(errors, valid_checks, field:, message:)
      elsif @atac && values.uniq.size > 1
        message = "feature_biotype MUST be the same for all ATAC features (found: #{values.uniq.join(', ')})"
        record_value_failure(errors, valid_checks, field:, message:)
      else
        record_value_pass(valid_checks, field)
      end
    end

    def validate_bool_values(errors, valid_checks, field_name, var_columns)
      return unless var_columns.include?(field_name)

      field = var_path(field_name)
      invalid = values_for_var(field_name).reject { |value| BOOL_VALUES.include?(value) }
      if invalid.any?
        message = "feature_is_filtered must be boolean true or false (found: #{invalid.first(3).join(', ')})"
        record_value_failure(errors, valid_checks, field:, message:)
      else
        record_value_pass(valid_checks, field)
      end
    end

    def validate_length_values(errors, valid_checks, var_columns)
      field_name = 'feature_length'
      return unless var_columns.include?(field_name)

      field = var_path(field_name)
      # uint: 0 is allowed (the median isoform length is a SHOULD, not enforced)
      invalid = values_for_var(field_name).reject { |value| value.match?(/\A\d+\z/) }
      if invalid.any?
        message = "feature_length must be an unsigned integer (found: #{invalid.first(3).join(', ')})"
        record_value_failure(errors, valid_checks, field:, message:)
      else
        record_value_pass(valid_checks, field)
      end
    end

    def validate_reference_values(errors, valid_checks, var_columns)
      field_name = 'feature_reference'
      return unless var_columns.include?(field_name)

      field = var_path(field_name)
      references = values_for_var(field_name).uniq
      biotypes = values_for_var('feature_biotype').uniq
      biotypes = ['gene'] if biotypes.empty?

      invalid = references.reject do |value|
        biotypes.any? { |biotype| @reference_policy.allowed?(value, biotype:) }
      end
      # An NCBITaxon term whose lineage ASAP cannot decide (NCBI taxonomy not loaded): not verified, a warning.
      unverified = invalid.select { |value| @reference_policy.lineage_unverifiable?(value) }
      invalid -= unverified
      if invalid.any?
        message = "feature_reference must use an allowed NCBITaxon lineage (#{Rules.feature_reference_policy_requirement_text}; found: #{invalid.first(3).join(', ')})"
        record_value_failure(errors, valid_checks, field:, message:)
      elsif unverified.any?
        valid_checks << { field: field, status: 'warning',
                          message: "feature_reference lineage not verified for #{unverified.first(3).join(', ')} " \
                                   '(NCBI taxonomy not loaded in ASAP)' }
      else
        record_value_pass(valid_checks, field)
      end
    end

    def validate_non_empty_values(errors, valid_checks, field_name, var_columns)
      return unless var_columns.include?(field_name)

      field = var_path(field_name)
      if values_for_var(field_name).any?
        record_value_pass(valid_checks, field)
      else
        message = "#{field_name} must not be empty"
        record_value_failure(errors, valid_checks, field:, message:)
      end
    end

    def record_value_failure(errors, valid_checks, field:, message:)
      errors << { field: field, message: message }
      valid_checks << { field: field, status: 'failed', message: message }
    end

    def record_value_pass(valid_checks, field)
      valid_checks << { field: field, status: 'passed', message: 'Value constraints satisfied' }
    end

    def column_names_for(layer)
      raw = @field_values[Rules.metadata_column_list_key(layer)] ||
            @field_values[Rules.metadata_column_list_key(layer).to_sym]
      Array(raw).map(&:to_s).reject(&:blank?)
    end

    def values_for_var(field_name)
      Array(@field_values[var_path(field_name)] || @field_values[var_path(field_name).to_sym])
        .map(&:to_s).map(&:strip).reject(&:blank?)
    end

    def var_path(field_name)
      Rules.field_path(@format, :var, field_name)
    end

  end
end
