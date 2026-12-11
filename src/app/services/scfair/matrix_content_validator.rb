# frozen_string_literal: true

module Scfair
  # Content of X, raw.X and layers (schema.md "X (Matrix Layers)", and the assay tables of schema_spatial.md,
  # schema_atac.md and schema_multiome.md), judged from the extract "matrices" summaries (written by the
  # extractor while streaming each matrix):
  # - every matrix with 50% or more zeros is a CSR matrix with implicit zeros; layers and raw.X have X's shape;
  # - the raw matrix (raw.X, or X without raw.X) follows the "raw" rules of the dataset's assay row:
  #   non-zero values are positive integers stored as float32, plus, per row of the tables, at least one
  #   non-zero value per cell, no two identical cells, and the Visium row counts and in_tissue rules.
  # A .h5mu file: mod['rna'] follows the scRNA-seq (UMI) row, mod['atac'] the unpaired scATAC-seq row.
  # A Loom file (maintainer decision 11): the same rules on the matrices in their AnnData role (the extractor
  # reads /attrs/anndata_mapping, else /matrix is X), except the CSR / implicit-zero rule, skipped because Loom
  # stores every matrix dense (genes x cells) and ASAP's H5AD export writes them as CSR.
  class MatrixContentValidator
    CHECK_ID = 'h5ad.matrix_encoding'
    LOOM_CHECK_ID = 'loom.matrix_encoding'
    FORMAT = 'h5ad'
    CSR = 'csr_matrix'

    # Rules per assay row: each cell has a non-zero value; no two identical cells.
    ROW_RULES = {
      core: { nonzero_rows: true, unique_rows: true },
      bead_based: { nonzero_rows: true, unique_rows: true },
      other_spatial: { nonzero_rows: true, unique_rows: false },
      unpaired_atac: { nonzero_rows: true, unique_rows: false },
      visium_spot_based: { nonzero_rows: false, unique_rows: false }
    }.freeze

    def initialize(extract:, format:, field_values:, resolver: nil)
      @extract = extract || {}
      @format = format.to_s
      @field_values = field_values || {}
      @resolver = resolver
      @errors = []
      @warnings = []
      @valid_checks = []
    end

    def call
      if !@extract['matrices'].is_a?(Hash)
        if loom?
          record('/matrix', 'warning', Rules.check_message(LOOM_CHECK_ID, 'content_not_verified', format: 'loom'))
        else
          record('X', 'warning', message('not_extracted'))
        end
      else
        validate_object(@extract['matrices'], prefix: '', family: dataset_family)
        validate_atac_modality
      end
      { errors: @errors, warnings: @warnings, valid_checks: @valid_checks }
    end

    private

    def message(code, **kwargs)
      Rules.check_message(CHECK_ID, code, format: @format, **kwargs)
    end

    def record(field, status, text, check_id: loom? ? LOOM_CHECK_ID : CHECK_ID)
      entry = { field: field, check_id: check_id, message: text }
      @errors << entry if status == 'failed'
      @warnings << entry if status == 'warning'
      @valid_checks << entry.merge(status: status)
    end

    def resolver
      @resolver ||= OntologyLineageResolver.new
    end

    def h5mu?
      @extract.dig('container', 'type').to_s == 'h5mu'
    end

    def loom?
      @format == 'loom'
    end

    # Format of the field value paths (obs/... or /col_attrs/...).
    def fields_format
      loom? ? 'loom' : FORMAT
    end

    def assay_terms
      @assay_terms ||= SpatialAssayHelper.assay_terms(@field_values, fields_format)
    end

    # The assay row whose "raw" rules apply: the spatial family, unpaired scATAC-seq (every assay unpaired),
    # or the core scRNA-seq rows. A paired assay stored as .h5ad has the core rules (schema_atac.md).
    def dataset_family
      return :core if h5mu?

      spatial = SpatialAssayHelper.dataset_spatial_family(@field_values, fields_format, resolver: resolver)
      return spatial if spatial

      classes = AssayProjectTypeHelper.atac_assay_classes(assay_terms, resolver: resolver)
      return :unpaired_atac if classes[:unpaired].any? && classes[:paired].empty? && classes[:other].empty?

      :core
    end

    def validate_atac_modality
      return unless h5mu?

      modality = Rules.multiome_extension_rules[:atac_modality]
      block = @extract.dig('multiome', 'modality', modality)
      # A missing modality is reported by MultiomeStructureValidator.
      return unless block.is_a?(Hash)

      matrices = block['matrices']
      unless matrices.is_a?(Hash)
        return record("mod/#{modality}/X", 'warning', message('atac_not_extracted', modality: modality))
      end
      # schema_multiome.md: mod['atac'] holds the raw counts of the unpaired scATAC-seq row (X, or raw.X).
      unless matrices.key?('X') || matrices.key?('raw/X')
        return record("mod/#{modality}/X", 'failed', message('atac_no_matrix', modality: modality))
      end

      validate_object(matrices, prefix: "mod/#{modality}/", family: :unpaired_atac)
    end

    def validate_object(matrices, prefix:, family:)
      x_shape = matrices.dig('X', 'shape')
      matrices.each do |path, summary|
        next unless summary.is_a?(Hash)

        name = "#{prefix}#{path}"
        loom_paths[name] = summary['loom_path'].to_s if loom? && summary['loom_path'].present?
        next record(name, 'failed', message('unreadable', matrix: label(name), detail: unreadable_detail(summary))) if summary['readable'] == false

        loom? ? skip_encoding(name) : validate_encoding(name, summary)
        validate_shape(name, summary, x_shape) unless path == 'X'
        validate_raw(name, summary, family) if summary['raw_counts']
      end
    end

    # "X", "raw.X", "layers['counts']", "mod['atac'].raw.X"; for Loom with the dataset: "raw.X (Loom /matrix)".
    def label(name)
      modality, path = name.match(%r{\Amod/([^/]+)/(.+)\z})&.captures || [nil, name]
      body = path.start_with?('layers/') ? "layers['#{path.delete_prefix('layers/')}']" : path.tr('/', '.')
      body = "#{body} (Loom #{loom_paths[name]})" if loom_paths[name]
      modality ? "mod['#{modality}'].#{body}" : body
    end

    def loom_paths
      @loom_paths ||= {}
    end

    # schema.md "X (Matrix Layers)": the scipy.sparse.csr_matrix rule concerns AnnData storage; a Loom matrix is
    # always dense, and ASAP's H5AD export writes CSR.
    def skip_encoding(name)
      record(name, 'skipped', Rules.check_message(LOOM_CHECK_ID, 'csr_skipped', format: 'loom', matrix: label(name)))
    end

    def unreadable_detail(summary)
      summary['error'].presence || "encoding #{summary['encoding'] || 'unknown'}, shape #{Array(summary['shape']).inspect}"
    end

    def validate_encoding(name, summary)
      n_values = summary['n_values'].to_i
      return if n_values.zero?

      n_zeros = summary['n_zeros'].to_i
      percent = format('%.1f', 100.0 * n_zeros / n_values)
      encoding = summary['encoding'].to_s
      if n_zeros * 2 < n_values
        return record(name, 'passed', message('encoding_passed', matrix: label(name), encoding: encoding, percent: percent))
      end

      if encoding != CSR
        record(name, 'failed', message('not_csr', matrix: label(name), encoding: encoding, percent: percent))
      elsif summary['n_explicit_zeros'].to_i.positive?
        record(name, 'failed', message('explicit_zeros', matrix: label(name), count: summary['n_explicit_zeros'].to_i))
      else
        record(name, 'passed', message('encoding_passed', matrix: label(name), encoding: encoding, percent: percent))
      end
    end

    def validate_shape(name, summary, x_shape)
      shape = summary['shape']
      return if x_shape.blank? || shape.blank? || shape == x_shape

      record(name, 'failed', message('shape_mismatch', matrix: label(name), shape: shape.join(' x '), x_shape: x_shape.join(' x ')))
    end

    def validate_raw(name, summary, family)
      matrix = label(name)
      failures = raw_value_failures(name, summary, matrix)
      failures += family == :visium_spot_based ? visium_row_failures(name, summary, matrix) : row_failures(name, summary, matrix, family)
      return unless failures.zero?

      record(name, 'passed', message('raw_passed', matrix: matrix, family: family_label(family), rules: rules_label(family)))
    end

    def raw_value_failures(name, summary, matrix)
      failures = 0
      details = value_details(summary)
      if details.any?
        record(name, 'failed', message('raw_values', matrix: matrix, details: details.join(', ')))
        failures += 1
      end
      dtype = summary['dtype'].to_s
      # Loom: values only; ASAP's H5AD export stores the raw counts as float32 whatever the Loom dtype.
      if loom?
        return failures if dtype == 'float32'

        record(name, 'skipped', Rules.check_message(LOOM_CHECK_ID, 'raw_dtype_skipped', format: 'loom', matrix: matrix,
                                                                                       dtype: dtype.presence || 'unknown'))
      elsif dtype != 'float32'
        record(name, 'failed', message('raw_dtype', matrix: matrix, dtype: dtype.presence || 'unknown'))
        failures += 1
      end
      failures
    end

    def value_details(summary)
      details = []
      details << "#{summary['n_negative']} negative" if summary['n_negative'].to_i.positive?
      if summary['n_non_integer'].to_i.positive?
        examples = Array(summary['non_integer_examples']).map { |v| v.to_s }.join(', ')
        details << "#{summary['n_non_integer']} not integers#{examples.present? ? " (e.g. #{examples})" : ''}"
      end
      details << "#{summary['n_nonfinite']} not finite (NaN or infinity)" if summary['n_nonfinite'].to_i.positive?
      details
    end

    def row_failures(name, summary, matrix, family)
      rules = ROW_RULES.fetch(family)
      failures = 0
      failures += empty_rows(name, summary, matrix, 'raw_empty_rows') if rules[:nonzero_rows]
      failures += duplicate_rows(name, summary, matrix, 'raw_duplicates') if rules[:unique_rows]
      failures
    end

    def empty_rows(name, block, matrix, code)
      count = block['n_empty_rows'].to_i
      return 0 unless count.positive?

      record(name, 'failed', message(code, matrix: matrix, count: count, examples: Array(block['empty_row_examples']).join(', ')))
      1
    end

    def duplicate_rows(name, block, matrix, code)
      count = block['n_duplicate_rows'].to_i
      return 0 unless count.positive?

      pairs = Array(block['duplicate_examples']).map { |pair| Array(pair).join(' = ') }.join('; ')
      record(name, 'failed', message(code, matrix: matrix, count: count, examples: pairs))
      1
    end

    # Visium spot-based (schema_spatial.md): each cell has a non-zero value when is_single is False; when it is
    # True, the unfiltered matrix (4992 rows, 14336 for CytAssist 11mm), in_tissue 1 cells non-zero and
    # distinct, and at least one in_tissue 0 cell with a non-zero value.
    def visium_row_failures(name, summary, matrix)
      return empty_rows(name, summary, matrix, 'raw_empty_rows') unless SpatialAssayHelper.spatial_is_single?(@field_values, fields_format)

      failures = 0
      rows = Rules.spatial_extension_rules[:raw_matrix_rows]
      assay = assay_terms.find { |term| rows[:by_assay].key?(term) }
      expected = assay ? rows[:by_assay][assay] : rows[:default]
      found = Array(summary['shape']).first.to_i
      if found != expected
        assays = assay || assay_terms.join(', ')
        record(name, 'failed', message('visium_rows', matrix: matrix, expected: expected, found: found, assay: assays))
        failures += 1
      end
      groups = summary['row_groups']
      unless groups.is_a?(Hash) && groups['in_tissue=1'].is_a?(Hash)
        record(name, 'warning', message('visium_in_tissue_not_verified', matrix: matrix))
        return failures + 1
      end

      failures += empty_rows(name, groups['in_tissue=1'], matrix, 'visium_in_tissue_empty')
      failures += duplicate_rows(name, groups['in_tissue=1'], matrix, 'visium_in_tissue_duplicates')
      out = groups['in_tissue=0']
      if out.is_a?(Hash) && out['n_rows'].to_i.positive? && out['n_empty_rows'].to_i == out['n_rows'].to_i
        record(name, 'failed', message('visium_out_of_tissue_empty', matrix: matrix, count: out['n_rows'].to_i))
        failures += 1
      end
      failures
    end

    def family_label(family)
      Rules.check_message(CHECK_ID, "family_#{family}", default: family.to_s.tr('_', ' '))
    end

    def rules_label(family)
      parts = [message(loom? ? 'rule_values_loom' : 'rule_values')]
      if family == :visium_spot_based
        parts << message(SpatialAssayHelper.spatial_is_single?(@field_values, fields_format) ? 'rule_visium_single' : 'rule_nonzero')
      else
        parts << message('rule_nonzero') if ROW_RULES.fetch(family)[:nonzero_rows]
        parts << message('rule_unique') if ROW_RULES.fetch(family)[:unique_rows]
      end
      parts.join('; ')
    end
  end
end
