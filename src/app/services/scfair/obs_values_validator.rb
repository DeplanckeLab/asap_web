# frozen_string_literal: true

module Scfair
  # Values and storage of the schema columns, from the per-column counts of the extract (rules.yaml column_values):
  # - obs.missing_values (schema.md General Requirements "Missing values"): every observation has a value in each
  #   REQUIRED obs column and in each present conditionally REQUIRED one (an error per column); a missing value in
  #   an OPTIONAL column is a warning.
  # - h5ad.column_types (each field's Type row): bool columns are numpy bool, categorical fields categorical with
  #   str categories; declared categories no observation uses are a warning. .h5ad, AnnData-Zarr and .h5mu only.
  # - obs.value_format: values as stored, before any trimming: the obs multi_value_fields join their terms with
  #   exactly the delimiter, with no empty term; their values and those of column_values.trimmed_obs have no
  #   leading or trailing whitespace.
  # Extracts made before these counts existed are reported as not verified (a warning), never as passed.
  class ObsValuesValidator
    MISSING_CHECK_ID = 'obs.missing_values'
    TYPES_CHECK_ID = 'h5ad.column_types'
    FORMAT_CHECK_ID = 'obs.value_format'
    EXAMPLES = 3
    # Any run of "|" with the spaces around it: each must be exactly the delimiter.
    SEPARATOR = /\s*\|+\s*/

    def initialize(field_values:, format:, extract: nil)
      @field_values = field_values || {}
      @format = format.to_s
      @extract = extract || {}
    end

    def call
      @errors = []
      @warnings = []
      @valid_checks = []
      validate_missing_values
      validate_value_format
      if @format == 'h5ad'
        validate_types
        validate_unused_categories
      end
      { errors: @errors, warnings: @warnings, valid_checks: @valid_checks }
    end

    private

    def obs_columns
      value = @field_values[FieldValuesFromExtract::OBS_COLUMNS_KEY]
      value.is_a?(Hash) ? value : nil
    end

    def var_columns
      value = @field_values[FieldValuesFromExtract::VAR_COLUMNS_KEY]
      value.is_a?(Hash) ? value : nil
    end

    def n_observations
      index = @extract.dig('obs', 'index')
      return index['n'].to_i if index.is_a?(Hash) && index['n'].present?

      Array(@field_values['matrix/n_obs']).first.to_i
    end

    def record(check_id, field, status, code, **kwargs)
      entry = CheckResult.build(check_id: check_id, field: field, status: status, code: code, format: @format, **kwargs)
      @errors << entry if status == 'failed'
      @warnings << entry if status == 'warning'
      @valid_checks << entry
    end

    def present_schema_obs_columns
      Array(@field_values[Rules.metadata_column_list_key('obs')]).map(&:to_s).select do |name|
        Rules.obs_column_requirement(name)
      end
    end

    def validate_missing_values
      columns = obs_columns
      if columns.nil?
        if present_schema_obs_columns.any?
          record(MISSING_CHECK_ID, 'obs', 'warning', 'not_extracted')
        end
        return
      end

      total = n_observations
      columns.sort.each do |name, info|
        requirement = Rules.obs_column_requirement(name)
        next if requirement.nil? || !info.is_a?(Hash) || info['n_missing'].nil?

        path = Rules.field_path(@format, :obs, name)
        count = info['n_missing'].to_i
        if count.zero?
          record(MISSING_CHECK_ID, path, 'passed', 'complete')
          next
        end

        examples = Array(info['missing_examples']).first(EXAMPLES).map(&:to_s).join(', ')
        if requirement == :optional
          record(MISSING_CHECK_ID, path, 'warning', 'missing_optional', count: count, total: total, examples: examples)
        else
          label = Rules.check_message(MISSING_CHECK_ID, "requirement_#{requirement == :required ? 'required' : 'conditional'}")
          record(MISSING_CHECK_ID, path, 'failed', 'missing', count: count, total: total, examples: examples,
                                                              requirement: label)
        end
      end
    end

    def validate_value_format
      columns = obs_columns
      if columns.nil?
        record(FORMAT_CHECK_ID, 'obs', 'warning', 'not_extracted') if format_checked_columns.any? { |name| present_schema_obs_columns.include?(name) }
        return
      end

      delimiter = Rules.multi_value_delimiter
      format_checked_columns.each do |name|
        block = @extract.dig('obs', 'columns', name)
        next unless block.is_a?(Hash) && columns.key?(name)

        values = Array(block['distinct_values']).map(&:to_s).reject { |value| value.strip.empty? }
        next if values.empty?

        path = Rules.field_path(@format, :obs, name)
        multi = Rules.multi_value_field?(name)
        bad = values.filter_map do |value|
          issues = value_format_issues(value, multi, delimiter)
          [value, issues] if issues.any?
        end
        if bad.any?
          issues = bad.flat_map(&:last).uniq.map do |issue|
            Rules.check_message(FORMAT_CHECK_ID, "issue_#{issue}", format: @format, delimiter: delimiter)
          end
          examples = bad.first(EXAMPLES).map { |value, _| value.inspect }.join(', ')
          record(FORMAT_CHECK_ID, path, 'failed', 'bad_format', path: path, count: bad.size, issues: issues.join(', '),
                                                                examples: examples)
        elsif block['truncated']
          record(FORMAT_CHECK_ID, path, 'warning', 'partial', path: path, count: values.size)
        else
          record(FORMAT_CHECK_ID, path, 'passed', 'passed', path: path)
        end
      end
    end

    def format_checked_columns
      multi = Rules.multi_value_fields_config[:fields].select { |_name, cfg| cfg[:layer].to_s == 'obs' }.keys
      (multi + Rules.trimmed_obs_fields).uniq
    end

    # [:spaces, :delimiter, :empty] issues of one value as stored.
    def value_format_issues(value, multi, delimiter)
      issues = []
      issues << :spaces if value != value.strip
      return issues unless multi

      text = value.strip
      issues << :delimiter if text.scan(SEPARATOR).any? { |separator| separator != delimiter }
      issues << :empty if text.include?('|') && text.split(SEPARATOR, -1).any?(&:empty?)
      issues
    end

    def validate_types
      obs_info = obs_columns
      var_info = var_columns
      stale = []
      stale << 'obs' if obs_info.nil? && present_schema_obs_columns.any? { |name| Rules.column_type_for(:obs, name) }
      stale << 'var' if var_info.nil? && present_var_columns.any? { |name| Rules.column_type_for(:var, name) }
      record(TYPES_CHECK_ID, 'obs', 'warning', 'not_extracted', paths: stale.join(', ')) if stale.any?

      check_layer_types(:obs, obs_info, 'obs') if obs_info
      check_layer_types(:var, var_info, 'var') if var_info
      check_modality_var_types
    end

    def present_var_columns
      Array(@field_values[Rules.metadata_column_list_key('var')]).map(&:to_s)
    end

    def check_layer_types(layer, info, prefix)
      info.sort.each do |name, block|
        type = Rules.column_type_for(layer, name)
        next if type.nil? || !block.is_a?(Hash) || block['dtype'].blank?

        check_type("#{prefix}/#{name}", type, block['dtype'].to_s)
      end
    end

    # .h5mu: mod['atac'].var (the extract var is mod['rna'].var).
    def check_modality_var_types
      modalities = @extract.dig('multiome', 'modality')
      return unless modalities.is_a?(Hash)

      modalities.each do |modality, block|
        columns = block.is_a?(Hash) ? block.dig('var', 'columns') : nil
        next unless columns.is_a?(Hash)

        columns.sort.each do |name, column|
          type = Rules.column_type_for(:var, name)
          next if type.nil? || !column.is_a?(Hash) || column['dtype'].blank?

          check_type("mod/#{modality}/var/#{name}", type, column['dtype'].to_s)
        end
      end
    end

    def check_type(path, type, dtype)
      if type[:dtypes].include?(dtype)
        record(TYPES_CHECK_ID, path, 'passed', 'passed', found: dtype)
      else
        record(TYPES_CHECK_ID, path, 'failed', 'wrong_type', expected: type[:label], found: dtype)
      end
    end

    def validate_unused_categories
      (obs_columns || {}).sort.each do |name, info|
        next unless info.is_a?(Hash) && info['n_unused_categories'].to_i.positive?
        next if Rules.obs_column_requirement(name).nil?

        path = Rules.field_path(@format, :obs, name)
        examples = Array(info['unused_categories']).first(EXAMPLES).map { |value| %("#{value}") }.join(', ')
        message = Rules.check_message(TYPES_CHECK_ID, 'unused_categories', format: @format, path: path,
                                                                            count: info['n_unused_categories'].to_i,
                                                                            examples: examples)
        record(TYPES_CHECK_ID, "#{path}#categories", 'warning', 'unused_categories', message: message)
      end
    end
  end
end
