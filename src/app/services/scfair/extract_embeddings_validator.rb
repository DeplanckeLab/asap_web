# frozen_string_literal: true

module Scfair
  # Embedding / coordinate array checks from obsm and col_embeddings metadata in a minimal extract.
  #
  # scFAIR 7.1.0 (schema.md obsm, schema_spatial.md obsm['spatial']): every obsm value is a
  # numpy.ndarray of shape (n_obs, m) with m >= 2, X_{suffix} embeddings included.
  class ExtractEmbeddingsValidator
    X_EMBEDDING_KEY = /\AX_[A-Za-z][A-Za-z0-9_.-]*\z/
    MIN_COLUMNS = 2
    CHECK_ID = 'h5ad.embeddings'
    # numpy dtype kinds allowed for an X_{suffix} embedding.
    NUMERIC_KINDS = %w[f i u].freeze
    PAIRWISE_SECTIONS = %w[obsp varm varp].freeze

    # stale_warning: warn when the extract predates the obsp/varm/varp summary (false for a .h5mu modality, whose
    # extract part is built by MultiomeStructureValidator).
    def initialize(extract:, format:, stale_warning: true)
      @extract = extract || {}
      @format = format.to_s
      @n_obs = @extract.dig('file_inventory', 'matrix', 'n_obs').to_i
      @stale_warning = stale_warning
    end

    def call
      errors = []
      warnings = []
      valid_checks = []

      embedding_sections.each do |section|
        section.each do |key, meta|
          path = embedding_path(key)
          validate_embedding(path, key, meta, errors, warnings)
        end
      end
      validate_pairwise(errors, warnings) if @format == 'h5ad'

      total = embedding_sections.sum { |section| section.size }
      if total.positive?
        valid_checks << {
          field: summary_field,
          status: 'passed',
          message: "#{total} embedding(s) found"
        }
      else
        valid_checks << {
          field: summary_field,
          status: 'skipped',
          message: 'No embeddings present (optional per schema)'
        }
      end

      { errors: errors, warnings: warnings, valid_checks: valid_checks }
    end

    private

    def embedding_sections
      sections = []
      obsm = @extract['obsm']
      sections << obsm if obsm.is_a?(Hash) && obsm.any?

      col = @extract['col_embeddings']
      sections << col if col.is_a?(Hash) && col.any?

      sections
    end

    def embedding_path(key)
      key.to_s.start_with?('/') ? key.to_s : "obsm/#{key}"
    end

    def summary_field
      @format == 'loom' ? 'loom.embeddings' : 'obsm'
    end

    def embedding_base_key(path_or_key)
      path_or_key.to_s.sub(%r{\Aobsm/}, '').sub(%r{\A/col_attrs/}, '')
    end

    # Schema X_{suffix} keys (not X_spatial), named as such in the error message.
    def schema_x_embedding_key?(path_or_key)
      base = embedding_base_key(path_or_key)
      return false if base == 'X_spatial'

      base.match?(X_EMBEDDING_KEY)
    end

    def validate_embedding(path, key, meta, errors, warnings)
      obsm = path.start_with?('obsm/')
      # schema.md obsm: the value of each key MUST be a numpy.ndarray (a sparse matrix or a dataframe fails).
      if obsm && meta['type'].present? && meta['type'].to_s != 'array'
        errors << error(path, "obsm['#{key}'] MUST be a numpy.ndarray, found #{meta['type']}")
        return
      end
      validate_key(path, key, errors) if obsm

      shape = Array(meta['shape']).map(&:to_i)
      if shape.empty?
        errors << { field: path, message: 'Could not read embedding array' }
        return
      end

      if @n_obs.positive? && shape.first != @n_obs
        errors << { field: path, message: 'Embedding row count does not match n_obs' }
      end

      if shape.size != 2 || shape.last < MIN_COLUMNS
        kind = schema_x_embedding_key?(key) ? 'X_* embedding' : 'obsm array'
        errors << {
          field: path,
          message: "#{kind} must be 2D with at least #{MIN_COLUMNS} columns"
        }
      end

      if meta['has_inf'] == true
        errors << { field: path, message: 'Embedding contains infinity values' }
      end
      validate_x_values(path, key, meta, errors, warnings) if obsm && schema_x_embedding_key?(key)
    end

    def error(path, message)
      { field: path, check_id: CHECK_ID, message: message }
    end

    # schema.md X_{suffix}: {suffix} starts with a letter, then letters, digits, "_", "-", "."; MUST NOT be "spatial".
    def validate_key(path, key, errors)
      base = key.to_s
      return unless base.start_with?('X_')

      if base == 'X_spatial'
        errors << error(path, "obsm key X_spatial: the {suffix} of an X_{suffix} embedding MUST NOT be \"spatial\" " \
                              "(spatial coordinates go in obsm['spatial'])")
      elsif !base.match?(X_EMBEDDING_KEY)
        errors << error(path, "obsm key #{base}: the {suffix} of an X_{suffix} embedding MUST start with a letter and " \
                              "contain only letters, digits, '_', '-' or '.' (pattern ^[a-zA-Z][a-zA-Z0-9_.-]*$)")
      end
    end

    # schema.md X_{suffix}: numpy dtype kind "f", "i" or "u"; not all values NaN.
    def validate_x_values(path, key, meta, errors, warnings)
      kind = meta['dtype_kind'].presence || dtype_kind(meta['dtype'])
      if kind && !NUMERIC_KINDS.include?(kind)
        errors << error(path, "obsm['#{key}'] MUST have a numpy dtype kind of \"f\", \"i\" or \"u\", found #{meta['dtype']}")
      end
      if meta['all_nan'] == true
        errors << error(path, "obsm['#{key}'] MUST NOT contain only NaN values")
      elsif !meta.key?('all_nan') && meta['has_nan'] == true
        warnings << error(path, "Not verified: obsm['#{key}'] contains NaN values and the extract predates the all-NaN " \
                                'check; re-run the check to verify that not every value is NaN')
      end
    end

    # Kind of a numpy dtype name (older extracts record the dtype only).
    def dtype_kind(dtype)
      name = dtype.to_s
      return nil if name.blank?
      return 'f' if name.match?(/\A[<>|=]?(float|f\d)/)
      return 'u' if name.match?(/\A[<>|=]?(uint|u\d)/)
      return 'i' if name.match?(/\A[<>|=]?(int|i\d)/)
      return 'b' if name.match?(/\A[<>|=]?(bool|b1)/)

      'O'
    end

    # schema.md obsp, varm, varp: the size of the value of each key MUST NOT be zero.
    def validate_pairwise(errors, warnings)
      present = PAIRWISE_SECTIONS.select { |name| @extract.key?(name) }
      if present.empty?
        warnings << error('obsp', 'Not verified: the extract predates the obsp/varm/varp check; re-run the check to ' \
                                  'verify that no obsp, varm or varp value is empty') if @stale_warning
        return
      end

      present.each do |name|
        section = @extract[name]
        next unless section.is_a?(Hash)

        section.each do |key, meta|
          next unless meta.is_a?(Hash) && meta.key?('size') && meta['size'].to_i.zero?

          shape = Array(meta['shape']).join(' x ')
          errors << error("#{name}/#{key}", "#{name}['#{key}'] is empty (size 0#{", shape #{shape}" if shape.present?}): " \
                                            "the size of a value in #{name} MUST NOT be zero")
        end
      end
    end
  end
end
