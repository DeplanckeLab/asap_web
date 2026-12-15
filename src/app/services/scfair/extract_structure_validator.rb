# frozen_string_literal: true

module Scfair
  # Structural integrity checks derived from file_inventory in a minimal extract, and the file format rules
  # of the container the AnnData object was read from (extract "container"; schema.md General Requirements
  # "File formats", schema_spatial.md "File formats").
  class ExtractStructureValidator
    H5AD_REQUIRED_GROUPS = %w[obs var X].freeze
    # .h5mu: global obs, modalities under mod (their X and var: MultiomeStructureValidator).
    H5MU_REQUIRED_GROUPS = %w[obs mod].freeze
    LOOM_REQUIRED_GROUPS = %w[matrix col_attrs row_attrs attrs].freeze
    FILE_FORMAT_CHECK_ID = 'h5ad.file_format'

    # field_values (optional): the dataset's assays, for the rule that only a spatial dataset may be an
    # AnnData-Zarr store; without them that rule is skipped.
    def initialize(extract:, format:, project_compliance: false, field_values: nil, resolver: nil)
      @extract = extract || {}
      @format = format.to_s
      @inventory = @extract['file_inventory'] || {}
      @project_compliance = project_compliance
      @field_values = field_values
      @resolver = resolver
    end

    def call
      errors = []
      warnings = []
      valid_checks = []

      if @format == 'h5ad'
        validate_container(errors, warnings, valid_checks)
        validate_h5ad_structure(errors, warnings, valid_checks)
      else
        validate_loom_structure(errors, warnings, valid_checks)
      end

      { errors: errors, warnings: warnings, valid_checks: valid_checks }
    end

    private

    def container
      @extract['container'].is_a?(Hash) ? @extract['container'] : {}
    end

    def file_format_message(code, **kwargs)
      Rules.check_message(FILE_FORMAT_CHECK_ID, code, **kwargs)
    end

    def record_file_format(errors, warnings, valid_checks, field, status, code, **kwargs)
      entry = { field: field, check_id: FILE_FORMAT_CHECK_ID, message: file_format_message(code, **kwargs) }
      errors << entry if status == 'failed'
      warnings << entry if status == 'warning'
      valid_checks << entry.merge(status: status)
    end

    def validate_container(errors, warnings, valid_checks)
      validate_anndata_layout(errors, warnings, valid_checks) if container['type'].to_s == 'h5ad'
      validate_zarr_store(errors, warnings, valid_checks) if container['type'].to_s == 'zarr'
    end

    # schema.md "AnnData": HDF5-backed AnnData "as written by AnnData version 0.8.0 or greater". A file written
    # by an older anndata (extract container.legacy_anndata_layout) is read and checked all the same: a warning.
    # A file in the current layout gets no entry (an .h5ad has no file format entries otherwise).
    def validate_anndata_layout(errors, warnings, valid_checks)
      layout = container['legacy_anndata_layout'].to_s.strip
      return if layout.empty?

      record_file_format(errors, warnings, valid_checks, 'file_format.anndata_version', 'warning',
                         'anndata_legacy_layout', layout: layout)
    end

    # schema_spatial.md "File formats": an AnnData-Zarr store is written by AnnData (root encoding-type
    # "anndata"), is a .zarr directory or an uncompressed .zarr.zip archive rooted at the store, has
    # consolidated metadata (RECOMMENDED), holds a spatial dataset, and is not a SpatialData store.
    def validate_zarr_store(errors, warnings, valid_checks)
      encoding = container['root_encoding_type'].to_s
      if container['spatialdata']
        record_file_format(errors, warnings, valid_checks, 'file_format.zarr.root', 'failed', 'zarr_spatialdata')
      elsif encoding != 'anndata'
        record_file_format(errors, warnings, valid_checks, 'file_format.zarr.root', 'failed', 'zarr_root_encoding',
                           found: encoding.presence || 'none')
      else
        record_file_format(errors, warnings, valid_checks, 'file_format.zarr.root', 'passed', 'zarr_root_passed',
                           zarr_format: container['zarr_format'].to_s)
      end

      validate_zarr_zip(errors, warnings, valid_checks) if container['packaging'].to_s == 'zip'

      if container['consolidated']
        record_file_format(errors, warnings, valid_checks, 'file_format.zarr.consolidated', 'passed', 'zarr_consolidated')
      else
        record_file_format(errors, warnings, valid_checks, 'file_format.zarr.consolidated', 'warning', 'zarr_not_consolidated')
      end

      validate_zarr_spatial_dataset(errors, warnings, valid_checks)
    end

    def validate_zarr_zip(errors, warnings, valid_checks)
      zip = container['zip'].is_a?(Hash) ? container['zip'] : {}
      field = 'file_format.zarr.zip'
      unless zip['root_is_store']
        record_file_format(errors, warnings, valid_checks, field, 'failed', 'zarr_zip_root')
        return
      end

      compressed = zip['n_compressed_entries'].to_i
      if compressed.positive?
        record_file_format(errors, warnings, valid_checks, field, 'failed', 'zarr_zip_compressed',
                           count: compressed, total: zip['n_entries'].to_i)
      else
        record_file_format(errors, warnings, valid_checks, field, 'passed', 'zarr_zip_passed')
      end
    end

    # schema.md "File formats": only a spatial dataset MAY be submitted as an AnnData-Zarr store.
    def validate_zarr_spatial_dataset(errors, warnings, valid_checks)
      return if @field_values.nil?

      field = 'file_format.container'
      assays = SpatialAssayHelper.assay_terms(@field_values, 'h5ad')
      if assays.empty?
        valid_checks << { field: field, check_id: FILE_FORMAT_CHECK_ID, status: 'skipped',
                          message: file_format_message('zarr_spatial_skipped') }
      elsif SpatialAssayHelper.any_spatial_assay?(@field_values, 'h5ad', resolver: @resolver)
        record_file_format(errors, warnings, valid_checks, field, 'passed', 'zarr_spatial_passed')
      else
        record_file_format(errors, warnings, valid_checks, field, 'failed', 'zarr_not_spatial',
                           assays: assays.first(3).join(', '))
      end
    end

    def structure
      @inventory['structure'] || {}
    end

    def groups_present
      Array(structure['groups_present']).map(&:to_s)
    end

    def matrix
      @inventory['matrix'] || {}
    end

    def n_obs
      matrix['n_obs'].to_i
    end

    def n_vars
      matrix['n_vars'].to_i
    end

    def obs_columns
      Array(@inventory.dig('obs', 'column_names')).map(&:to_s)
    end

    def declared_obs_columns
      Array(@inventory.dig('obs', 'declared_column_names')).map(&:to_s)
    end

    def validate_h5ad_structure(errors, warnings, valid_checks)
      required = container['type'].to_s == 'h5mu' ? H5MU_REQUIRED_GROUPS : H5AD_REQUIRED_GROUPS
      missing_groups = required - groups_present
      if missing_groups.any?
        missing_groups.each do |group|
          errors << { field: group, message: "Missing #{group} group" }
        end
      end

      matrix_label = container['type'].to_s == 'h5mu' ? " (mod['rna'].X)" : ''
      if n_obs <= 0 || n_vars <= 0
        errors << { field: 'X', message: "AnnData has invalid or unreadable matrix shape#{matrix_label}" }
      elsif (mismatch = dimension_mismatch)
        errors << { field: 'X', check_id: STRUCTURE_CHECK_ID[@format], message: mismatch }
      else
        valid_checks << { field: 'X', message: "Matrix shape OK (#{n_obs} cells x #{n_vars} genes)" }
      end

      if groups_present.include?('obs')
        validate_column_order(errors, warnings)
        validate_obs_index(errors, warnings, valid_checks)
        validate_column_lengths(errors)
      else
        errors << { field: 'obs', message: 'Missing obs group' }
      end
    end

    STRUCTURE_CHECK_ID = { 'h5ad' => 'h5ad.structure', 'loom' => 'loom.structure' }.freeze

    def structure_message(code, **kwargs)
      Rules.check_message('h5ad.structure', code, **kwargs)
    end

    def record_structure(errors, warnings, valid_checks, field, status, code, **kwargs)
      entry = { field: field, check_id: STRUCTURE_CHECK_ID[@format], status: status,
                message: structure_message(code, **kwargs) }
      errors << entry if status == 'failed'
      warnings << entry if status == 'warning'
      valid_checks << entry
    end

    # The declared shape of X against the obs and var index lengths (extracts since the release review): a
    # mismatch makes the matrix unreadable (the extractor does not read it).
    def dimension_mismatch
      n_obs_index = matrix['obs_index_length']
      n_var_index = matrix['var_index_length']
      return nil if n_obs_index.nil? && n_var_index.nil?
      return nil if (n_obs_index.nil? || n_obs_index.to_i == n_obs) && (n_var_index.nil? || n_var_index.to_i == n_vars)

      structure_message('shape_failed', rows: n_obs, cols: n_vars, n_obs: n_obs_index.nil? ? 'unknown' : n_obs_index,
                                        n_vars: n_var_index.nil? ? 'unknown' : n_var_index)
    end

    # schema.md obs: the index MUST be unique (observation names).
    def validate_obs_index(errors, warnings, valid_checks)
      index = @extract.dig('obs', 'index')
      field = 'obs.index'
      unless index.is_a?(Hash)
        record_structure(errors, warnings, valid_checks, field, 'warning', 'index_not_extracted')
        return
      end

      issues = false
      if index['n_missing'].to_i.positive?
        record_structure(errors, warnings, valid_checks, field, 'failed', 'index_missing', count: index['n_missing'].to_i)
        issues = true
      end
      if index['n_duplicated'].to_i.positive?
        record_structure(errors, warnings, valid_checks, field, 'failed', 'index_duplicated',
                         count: index['n_duplicated'].to_i, values: index['n_duplicated_values'].to_i,
                         examples: Array(index['duplicated_examples']).first(3).map { |name| %("#{name}") }.join(', '))
        issues = true
      end
      record_structure(errors, warnings, valid_checks, field, 'passed', 'index_passed', count: index['n'].to_i) unless issues
    end

    # Each obs column has one value per observation; a column of another length is not read by the extractor.
    def validate_column_lengths(errors)
      mismatches = @inventory.dig('obs', 'length_mismatches')
      return unless mismatches.is_a?(Hash)

      expected = @format == 'loom' ? n_obs : (matrix['obs_index_length'] || n_obs)
      mismatches.sort.each do |column, length|
        path = Rules.field_path(@format, :obs, column)
        errors << { field: path, check_id: STRUCTURE_CHECK_ID[@format], status: 'failed',
                    message: structure_message('column_length', path: path, found: length, expected: expected) }
      end
    end

    def validate_column_order(errors, warnings)
      declared = declared_obs_columns
      return if declared.empty?

      stored = obs_columns.to_set
      missing_declared = declared.reject { |col| stored.include?(col) }.sort
      if missing_declared.any?
        errors << {
          field: 'obs',
          message: missing_column_order_error_message(missing_declared)
        }
      end

      extra = obs_columns.reject { |col| declared.include?(col) }.sort
      return if extra.empty?

      warnings << {
        field: 'obs',
        message: extra_column_order_warning_message(extra)
      }
    end

    def format_column_name_list(columns, limit: 15)
      return '' if columns.empty?

      if columns.size <= limit
        columns.join(', ')
      else
        "#{columns.first(limit).join(', ')} (+#{columns.size - limit} more)"
      end
    end

    def extra_column_order_warning_message(extra)
      names = format_column_name_list(extra)
      if extra.size == 1
        "The obs column #{names} is stored in the file but not listed in the obs column-order attribute. " \
          'The column-order attribute should list every stored obs column.'
      else
        "The obs columns #{names} are stored in the file but not listed in the obs column-order attribute. " \
          'The column-order attribute should list every stored obs column.'
      end
    end

    def missing_column_order_error_message(missing_declared)
      names = format_column_name_list(missing_declared, limit: 8)
      if missing_declared.size == 1
        "The obs column-order attribute lists #{names}, which is not stored in the file. " \
          'The obs table and column-order attribute are inconsistent.'
      else
        "The obs column-order attribute lists #{missing_declared.size} columns not stored in the file: #{names}. " \
          'The obs table and column-order attribute are inconsistent.'
      end
    end

    def validate_loom_structure(errors, warnings, valid_checks)
      missing_groups = LOOM_REQUIRED_GROUPS - groups_present
      missing_groups.each do |group|
        errors << { field: 'loom', message: "Missing /#{group} group" }
      end

      if n_obs <= 0 || n_vars <= 0
        errors << { field: 'loom', message: 'Loom file missing /matrix dataset or invalid shape' }
      else
        valid_checks << {
          field: 'dimensions',
          message: "Matrix dimensions: #{n_obs} cells, #{n_vars} genes"
        }
      end

      if obs_columns.include?('CellID')
        valid_checks << { field: '/col_attrs/CellID', message: 'Found /col_attrs/CellID' }
      else
        warnings << { field: '/col_attrs/CellID', message: 'Missing /col_attrs/CellID (recommended for observation identifiers)' }
      end
      validate_obs_index(errors, warnings, valid_checks) if obs_columns.include?('CellID') || @extract.dig('obs', 'index')
      validate_column_lengths(errors)

      if structure['anndata_mapping_present']
        valid_checks << { field: '/attrs/anndata_mapping', message: 'Found anndata_mapping manifest' }
      elsif @project_compliance
        warnings << {
          field: '/attrs/anndata_mapping',
          message: 'Missing anndata_mapping manifest (ASAP writes /attrs/anndata_mapping from Annots before validation, download, and H5AD export)'
        }
      end
    end
  end
end
