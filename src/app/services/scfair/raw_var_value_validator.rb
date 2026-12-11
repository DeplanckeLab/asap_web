# frozen_string_literal: true

module Scfair
  # Values of the raw.var feature columns. schema.md "var and raw.var": each feature column is "REQUIRED in the var
  # dataframe and if present, also in the raw.var dataframe", with the same value rules; schema_atac.md "var for
  # ATAC features" applies to the var and raw.var of an unpaired .h5ad and to mod['atac'] of a .h5mu file.
  #
  # The extract compares each raw.var column with the var column of the same name (the index being identical): a
  # column with the same values is only marked equal_to_var; a column that differs carries the rows that differ
  # (diff_rows, diff_values) or all its values (per_feature_values), as does a column var lacks. The var value checks
  # (VarMetadataValidator, and the column checks of VarCrossFieldValidator) run on a copy of the field values whose
  # var columns are those of raw.var; when every column equals var's, the var cross-field results stand for raw.var
  # (same values, same verdict) and are not computed again. Results are reported per raw.var column, as
  # var.cross_field.raw_var.<column>, with messages naming raw.var. The index, its identity with var's and the
  # columns present are checked by VarCrossFieldValidator (var.cross_field.raw_var).
  class RawVarValueValidator
    CHECK_PREFIX = 'var.cross_field.raw_var'
    CROSS_PREFIX = VarCrossFieldValidator::CHECK_PREFIX
    SERIES_SUFFIX = '#series'
    FILTERED_FIELD = 'feature_is_filtered'
    STATUS_RANK = { 'skipped' => 0, 'passed' => 1, 'warning' => 2, 'failed' => 3 }.freeze
    # var.cross_field checks of each column (all columns also get the VarMetadataValidator value check of var/<column>).
    GENE_CROSS_CHECKS = {
      'feature_biotype' => [],
      'feature_length' => [],
      'feature_name' => %w[feature_name.index],
      'feature_reference' => %w[feature_reference],
      'feature_type' => %w[feature_type],
      'feature_chromosome' => %w[feature_chromosome]
    }.freeze
    # schema_atac.md: feature_name, feature_reference, feature_length and feature_type MAY be present and are not
    # checked for ATAC features.
    ATAC_CROSS_CHECKS = {
      'feature_biotype' => [],
      'feature_chromosome' => %w[atac.feature_chromosome]
    }.freeze

    # var_checks: the var results of VarCrossFieldValidator, taken for raw.var when its columns equal var's.
    def initialize(field_values:, format:, lookup:, atac_features:, var_checks: [])
      @field_values = field_values || {}
      @format = format.to_s
      @lookup = lookup
      @atac = atac_features
      @var_checks = Array(var_checks)
    end

    def call
      errors = []
      valid_checks = []
      raw_var = raw_info['var']
      return { errors:, valid_checks: } unless raw_var.is_a?(Hash)

      checked = cross_checks.keys & Array(raw_var['column_names']).map(&:to_s)
      return { errors:, valid_checks: } if checked.empty?

      columns = raw_var['columns']
      reason = skip_reason(raw_var, columns)
      if reason
        checked.each do |name|
          valid_checks << { field: check_id(name), status: 'skipped', message: "raw.var #{name} values not checked: #{reason}" }
        end
        return { errors:, valid_checks: }
      end

      series = checked.index_with { |name| raw_series(name, columns[name]) }
      results = column_results(series.compact)
      checked.each do |name|
        entry = column_entry(name, series[name], results)
        valid_checks << entry
        errors << entry.except(:status) if entry[:status] == 'failed'
      end
      { errors:, valid_checks: }
    end

    private

    def raw_info
      raw = @field_values[FieldValuesFromExtract::RAW_KEY]
      raw.is_a?(Hash) ? raw : {}
    end

    def cross_checks
      @atac ? ATAC_CROSS_CHECKS : GENE_CROSS_CHECKS
    end

    def check_id(name)
      "#{CHECK_PREFIX}.#{name}"
    end

    def skip_reason(raw_var, columns)
      return 'the raw.var index is not the var index (var.cross_field.raw_var)' unless raw_var['index_matches_var'] == true
      return 'the extract does not compare raw.var with var (extracted before this check existed)' unless columns.is_a?(Hash)

      nil
    end

    # The values of a raw.var column: var's when equal, var's with the rows that differ replaced, or its own. nil
    # when they cannot be rebuilt (no entry, or rows that do not fit the var column).
    def raw_series(name, block)
      return nil unless block.is_a?(Hash)
      return Array(block['per_feature_values']).map(&:to_s) if block.key?('per_feature_values')

      var = var_series(name)
      return var if block['equal_to_var'] == true

      rows = Array(block['diff_rows'])
      values = Array(block['diff_values']).map(&:to_s)
      return nil if var.empty? || rows.size != values.size
      return nil unless rows.all? { |row| row.is_a?(Integer) && row >= 0 && row < var.size }

      rebuilt = var.dup
      rows.each_with_index { |row, i| rebuilt[row] = values[i] }
      rebuilt
    end

    def var_series(name)
      @var_series ||= {}
      @var_series[name] ||= begin
        key = "#{var_path(name)}#{SERIES_SUFFIX}"
        Array(@field_values[key] || @field_values[key.to_sym]).map(&:to_s)
      end
    end

    def var_path(name)
      Rules.field_path(@format, :var, name)
    end

    # { field => [entries] } of the var value checks run on raw.var.
    def column_results(series)
      raw_values = raw_field_values(series)
      metadata = VarMetadataValidator.new(field_values: raw_values, format: @format, atac_features: @atac, values_only: true).call
      cross = if same_as_var?(series)
                @var_checks
              else
                VarCrossFieldValidator.new(field_values: raw_values, format: @format, lookup: @lookup, atac_features: @atac,
                                           columns_only: true).call[:valid_checks]
              end
      (Array(metadata[:valid_checks]) + Array(cross)).group_by { |entry| entry[:field].to_s }
    end

    # Every schema column of raw.var equal to var's and var holding no other: the column checks of var apply as they are.
    def same_as_var?(series)
      columns = raw_info.dig('var', 'columns') || {}
      return false unless series.keys.all? { |name| columns.dig(name, 'equal_to_var') == true }

      series.keys.sort == (cross_checks.keys.select { |name| var_series(name).any? }).sort
    end

    # The field values with the var columns of raw.var (the index, uns and obs stay those of the dataset).
    def raw_field_values(series)
      out = @field_values.reject { |key, _| var_column_key?(key.to_s) }
      out.delete(FieldValuesFromExtract::RAW_KEY)
      out[Rules.metadata_column_list_key('var')] = Array(raw_info.dig('var', 'column_names')).map(&:to_s)
      series.each do |name, values|
        out[var_path(name)] = values.uniq.reject(&:blank?)
        out["#{var_path(name)}#{SERIES_SUFFIX}"] = values
      end
      out
    end

    def var_column_key?(key)
      (Rules.required_var_fields.map(&:to_s) | cross_checks.keys).any? do |name|
        key == var_path(name) || key == "#{var_path(name)}#{SERIES_SUFFIX}"
      end
    end

    def column_entry(name, series, results)
      field = check_id(name)
      if series.nil?
        return { field:, status: 'skipped', message: "raw.var #{name} values not checked: the extract holds no usable values for it" }
      end

      checks = [var_path(name)] + cross_checks[name].map { |check| "#{CROSS_PREFIX}.#{check}" }
      entries = checks.flat_map { |check| Array(results[check]) }
      if entries.empty?
        return { field:, status: 'skipped', message: "raw.var #{name} (#{provenance(name, series)}): no value check applies" }
      end

      status = entries.map { |entry| entry[:status].to_s }.max_by { |value| STATUS_RANK.fetch(value, 0) }
      messages = entries.select { |entry| entry[:status].to_s == status }.map { |entry| entry[:message].to_s }.uniq
      { field:, status:, message: "raw.var #{name} (#{provenance(name, series)}): #{messages.join('; ')}" }
    end

    def provenance(name, series)
      block = raw_info.dig('var', 'columns', name) || {}
      return 'identical to var' if block['equal_to_var'] == true

      var = var_series(name)
      return 'not in var' if var.empty? || var.size != series.size

      differing = series.each_index.count { |i| series[i] != var[i] }
      "#{differing} of #{series.size} values differ from var"
    end
  end
end
