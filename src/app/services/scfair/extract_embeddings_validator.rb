# frozen_string_literal: true

module Scfair
  # Embedding / coordinate array checks from obsm and col_embeddings metadata in a minimal extract.
  #
  # scFAIR 7.1.0 (schema.md obsm, schema_spatial.md obsm['spatial']): every obsm value is a
  # numpy.ndarray of shape (n_obs, m) with m >= 2, X_{suffix} embeddings included.
  class ExtractEmbeddingsValidator
    X_EMBEDDING_KEY = /\AX_[A-Za-z][A-Za-z0-9_.-]*\z/
    MIN_COLUMNS = 2

    def initialize(extract:, format:)
      @extract = extract || {}
      @format = format.to_s
      @n_obs = @extract.dig('file_inventory', 'matrix', 'n_obs').to_i
    end

    def call
      errors = []
      warnings = []
      valid_checks = []

      embedding_sections.each do |section|
        section.each do |key, meta|
          path = embedding_path(key)
          validate_embedding(path, key, meta, errors)
        end
      end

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

    def validate_embedding(path, key, meta, errors)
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
    end
  end
end
