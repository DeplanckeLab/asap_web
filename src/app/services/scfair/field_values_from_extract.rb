# frozen_string_literal: true

module Scfair
  # Converts a minimal extract document into the flat field_values hash used by compliance validators.
  class FieldValuesFromExtract
    ARRAY_MARKER = '__array__'
    # Value of a nested group of the spatial extension (e.g. an empty uns/spatial library dict).
    GROUP_MARKER = '__group__'
    # Internal per-dataset summaries (hashes) read by validators; not part of stored reports.
    OBS_CATEGORY_COUNTS_KEY = 'obs#category_counts'
    RAW_KEY = 'raw#info'
    # obs['segment_id'] per spatial library (extract obs.segment_ids), read by SpatialObsValidator.
    SEGMENT_IDS_KEY = 'obs#segment_ids'
    # Segmentation summary per spatial library (extract extensions.spatial.segmentation), read by
    # SpatialStructureValidator.
    SEGMENTATION_KEY = 'spatial#segmentation'
    # Per schema obs column (extract obs.columns without the values): n_missing, missing_examples, dtype, unused
    # categories, readable; present only for extracts that count missing values (ObsValuesValidator).
    OBS_COLUMNS_KEY = 'obs#columns'
    # Per schema var column: dtype; present only for extracts that record it.
    VAR_COLUMNS_KEY = 'var#columns'
    # 0-based indices of the all-zero features of X and raw/X ({ 'X' => [...], 'raw/X' => [...] }), recorded when
    # raw.X exists (feature_is_filtered rules, VarCrossFieldValidator).
    ZERO_FEATURES_KEY = 'matrices#zero_features'
    # AnnData roles of the matrices of the extract ('X', 'raw/X', 'layers/<name>'), readable or not: a Loom file has
    # no AnnData raw summary (RAW_KEY), so whether it has a raw.X is read here (VarCrossFieldValidator).
    MATRIX_ROLES_KEY = 'matrices#roles'
    INTERNAL_KEYS = [OBS_CATEGORY_COUNTS_KEY, RAW_KEY, SEGMENT_IDS_KEY, SEGMENTATION_KEY, OBS_COLUMNS_KEY,
                     VAR_COLUMNS_KEY, ZERO_FEATURES_KEY, MATRIX_ROLES_KEY].freeze
    # Validators get every value (row-level var checks pair the full series). Stored reports
    # only need display values: see .persistable.
    PERSISTED_VALUES_LIMIT = 200
    PERSIST_OMIT_SUFFIXES = ['#series'].freeze

    def self.call(extract, format:)
      new(extract, format: format).call
    end

    # Copy of field_values for stored compliance reports (fix form, summary cards, check
    # popups): drops per-cell combinations and full var series, and caps long value lists as
    # before. Ontology label pairs, and the ID/label columns they fill, stay whole.
    def self.persistable(field_values)
      values = field_values || {}
      paired_bases = values.keys.filter_map { |key| key.to_s.delete_suffix('#label_pairs') if key.to_s.end_with?('#label_pairs') }
      label_paths = paired_bases.filter_map do |id_path|
        label_field = Rules.label_pairs[id_path.split('/').last]
        id_path.sub(%r{[^/]+\z}, label_field) if label_field.present?
      end
      uncapped = (paired_bases + label_paths).to_set

      values.each_with_object({}) do |(key, value), out|
        name = key.to_s
        next if name == ObsCombinations::KEY || INTERNAL_KEYS.include?(name)
        next if PERSIST_OMIT_SUFFIXES.any? { |suffix| name.end_with?(suffix) }

        out[key] = if value.is_a?(Array) && !name.end_with?('#label_pairs') && !uncapped.include?(name)
                     value.first(PERSISTED_VALUES_LIMIT)
                   else
                     value
                   end
        out[key] = EchoCap.value(out[key]) # a long uns string is shown cut
      end
    end

    def initialize(extract, format:)
      @extract = deep_stringify(extract || {})
      @format = format.to_s
    end

    def call
      out = {}
      merge_inventory!(out)
      merge_uns!(out)
      merge_uns_entries!(out)
      merge_raw!(out)
      merge_paired_fields!(out)
      merge_obs_columns!(out)
      merge_obs_combinations!(out)
      merge_var!(out)
      merge_obsm!(out)
      merge_col_embeddings!(out)
      merge_extensions!(out)
      out
    end

    private

    def deep_stringify(value)
      case value
      when Hash
        value.each_with_object({}) { |(k, v), h| h[k.to_s] = deep_stringify(v) }
      when Array
        value.map { |v| deep_stringify(v) }
      else
        value
      end
    end

    def inventory
      @extract['file_inventory'] || {}
    end

    def obs_prefix
      @format == 'h5ad' ? 'obs' : '/col_attrs'
    end

    def var_prefix
      @format == 'h5ad' ? 'var' : '/row_attrs'
    end

    def uns_prefix
      @format == 'h5ad' ? 'uns' : '/attrs'
    end

    def field_path(layer, name)
      Rules.field_path(@format, layer, name)
    end

    def merge_inventory!(out)
      matrix = inventory['matrix'] || {}
      n_obs = matrix['n_obs']
      out['matrix/n_obs'] = [n_obs.to_s] if n_obs.present?

      obs_cols = Array(inventory.dig('obs', 'column_names')).map(&:to_s)
      var_cols = Array(inventory.dig('var', 'column_names')).map(&:to_s)
      uns_keys = Array(inventory.dig('uns', 'top_level_keys')).map(&:to_s)

      out[Rules.metadata_column_list_key('obs')] = obs_cols if obs_cols.any?
      out[Rules.metadata_column_list_key('var')] = var_cols if var_cols.any?
      out[Rules.metadata_column_list_key('uns')] = uns_keys if uns_keys.any?

      structure = inventory['structure'] || {}
      if structure.key?('anndata_mapping_present')
        out['/attrs/anndata_mapping'] = [structure['anndata_mapping_present'].to_s]
      end
    end

    # Scalar uns values, and their stored type ("integer", "string", "boolean") as "<path>#type": validators
    # read values as strings, so the type tells an int 115 from a str "115" (UnsEnsemblValidator accepts both).
    def merge_uns!(out)
      (@extract['uns'] || {}).each do |key, entry|
        next unless entry.is_a?(Hash)

        value = entry['value']
        next if value.nil?

        path = field_path(:uns, key)
        out[path] = [value.to_s]
        out["#{path}#type"] = [entry['type'].to_s] if entry['type'].present?
      end
    end

    # Kind ("scalar", "array", "group") and size of every uns key, as "<path>#kind" and
    # "<path>#size"; small string lists (batch_condition, {column}_colors) also fill <path>
    # with their values, so a list and a one-item scalar read the same way. A string scalar
    # also gets "<path>#utf8" ("true" / "false"): whether its stored bytes are strict UTF-8,
    # which the decoded value cannot show (the extractor replaces invalid bytes).
    def merge_uns_entries!(out)
      entries = inventory.dig('uns', 'entries') || {}
      entries.each do |key, entry|
        next unless entry.is_a?(Hash)

        path = field_path(:uns, key)
        out["#{path}#kind"] = [entry['kind'].to_s]
        out["#{path}#size"] = [entry['size'].to_i.to_s]
        out["#{path}#dtype"] = [entry['dtype'].to_s] if entry['dtype'].present?
        out["#{path}#utf8"] = [entry['utf8'].to_s] if [true, false].include?(entry['utf8'])
        out[path] = entry['values'].map(&:to_s) if entry['values'].is_a?(Array)
      end

      counts = inventory.dig('obs', 'category_counts')
      out[OBS_CATEGORY_COUNTS_KEY] = counts if counts.is_a?(Hash) && counts.any?
    end

    # AnnData raw summary (H5AD only): { 'present', 'x_present', 'var' => { 'column_names',
    # 'n_vars', 'index_matches_var' } }; the matrix roles and the all-zero features of X and raw.X (H5AD and Loom).
    def merge_raw!(out)
      raw = @extract['raw']
      out[RAW_KEY] = raw if raw.is_a?(Hash)

      matrices = @extract['matrices']
      return unless matrices.is_a?(Hash)

      out[MATRIX_ROLES_KEY] = matrices.keys.map(&:to_s)

      zeros = %w[X raw/X].each_with_object({}) do |path, found|
        indices = matrices.dig(path, 'zero_feature_indices')
        found[path] = indices.map(&:to_i) if indices.is_a?(Array)
      end
      out[ZERO_FEATURES_KEY] = zeros if zeros.any?
    end

    def merge_paired_fields!(out)
      merge_paired_layer!('obs', out)
      merge_paired_layer!('uns', out)
    end

    def merge_paired_layer!(layer, out)
      pairs_root = (@extract.dig('paired_fields', layer) || {})
      pairs_root.each do |id_field, block|
        next unless block.is_a?(Hash)

        label_field = block['label_field'].to_s
        pairs = Array(block['pairs'])
        next if pairs.empty?

        layer_sym = layer == 'uns' ? :uns : :obs
        id_path = field_path(layer_sym, id_field)
        pair_tokens = pairs.filter_map do |pair|
          id_val = pair['id'].to_s.strip
          label_val = pair['label'].to_s.strip
          next if id_val.blank? || label_val.blank?

          "#{id_val} || #{label_val}"
        end
        # Ontology label pairs are not capped: every cell type / tissue / ... must be validated.
        out["#{id_path}#label_pairs"] = pair_tokens.uniq if pair_tokens.any?

        ids = pairs.filter_map { |pair| pair['id'].to_s.strip }.reject(&:blank?).uniq
        out[id_path] = ids if ids.any?

        if layer == 'obs' && label_field.present?
          labels = pairs.map { |p| p['label'].to_s }.reject(&:blank?).uniq
          out[field_path(:obs, label_field)] = labels if labels.any?
        end
      end
    end

    # Every schema obs column the extract lists. Extracts since the release review list the ID and label columns of
    # pairs too, with every value as stored: an ID is then validated on every observation that holds it, label or
    # not (merge_paired_fields! fills it from the pairs alone for older extracts).
    def merge_obs_columns!(out)
      columns = @extract.dig('obs', 'columns') || {}
      info = {}
      columns.each do |name, block|
        next unless block.is_a?(Hash)

        if block.key?('n_missing') || block.key?('readable')
          info[name.to_s] = block.except('distinct_values', 'value_counts', 'truncated')
        end
        values = Array(block['distinct_values']).map(&:to_s).reject(&:blank?)
        next if values.empty?

        out[field_path(:obs, name)] = values
        # Storage dtype (the int-typed spatial columns read it as "<path>#dtype").
        out["#{field_path(:obs, name)}#dtype"] = [block['dtype'].to_s] if block['dtype'].present?
      end
      out[OBS_COLUMNS_KEY] = info if info.any?
    end

    def merge_obs_combinations!(out)
      combinations = @extract.dig('obs', 'combinations')
      out[ObsCombinations::KEY] = combinations if combinations.is_a?(Hash) && combinations.any?

      segment_ids = @extract.dig('obs', 'segment_ids')
      out[SEGMENT_IDS_KEY] = segment_ids if segment_ids.is_a?(Hash) && segment_ids.any?
    end

    def merge_var!(out)
      var = @extract['var'] || {}
      index_values = Array(var.dig('index', 'per_feature_values')).map(&:to_s)
      if index_values.any?
        index_path = Rules.var_index_file_path(@format)
        out[index_path] = index_values.uniq.reject(&:blank?)
        # Keep the full ordered index series: uniqueness/format/release checks need all rows.
        out["#{index_path}#series"] = index_values
      end

      dtypes = (var['columns'] || {}).each_with_object({}) do |(name, block), info|
        info[name.to_s] = { 'dtype' => block['dtype'].to_s } if block.is_a?(Hash) && block['dtype'].present?
      end
      out[VAR_COLUMNS_KEY] = dtypes if dtypes.any?

      (var['columns'] || {}).each do |name, block|
        series = Array(block['per_feature_values']).map(&:to_s)
        next if series.empty?

        path = field_path(:var, name)
        out[path] = series.uniq.reject(&:blank?)
        out["#{path}#series"] = series
      end
    end

    def merge_obsm!(out)
      (@extract['obsm'] || {}).each do |key, meta|
        store_array_meta!(out, "obsm/#{key}", meta)
      end
    end

    def merge_col_embeddings!(out)
      (@extract['col_embeddings'] || {}).each do |path, meta|
        store_array_meta!(out, path.to_s, meta)
      end
    end

    def merge_extensions!(out)
      (@extract['extensions'] || {}).each do |name, block|
        prefix = extension_prefix(name)
        next if prefix.blank? || !block.is_a?(Hash)

        (block['scalars'] || {}).each do |rel, scalar|
          next unless scalar.is_a?(Hash)

          path = "#{prefix}/#{rel}"
          out[path] = [scalar['value'].to_s]
        end

        (block['arrays'] || {}).each do |rel, arr|
          store_array_meta!(out, "#{prefix}/#{rel}", arr)
        end

        next unless name.to_s == 'spatial'

        Array(block['groups']).each do |rel|
          path = "#{prefix}/#{rel}"
          out[path] = [GROUP_MARKER] unless out.key?(path)
        end
        out[SEGMENTATION_KEY] = block['segmentation'] if block['segmentation'].is_a?(Hash)
      end
    end

    def extension_prefix(name)
      case @format
      when 'h5ad'
        {
          'spatial' => 'uns/spatial',
          'genetic_perturbations' => 'uns/genetic_perturbations'
        }[name.to_s]
      when 'loom'
        {
          'spatial' => '/attrs/spatial',
          'genetic_perturbations' => '/attrs/genetic_perturbations'
        }[name.to_s]
      end
    end

    def store_array_meta!(out, path, meta)
      return unless meta.is_a?(Hash)

      shape = Array(meta['shape']).map(&:to_i)
      # Small 1-D string arrays carry their values (e.g. perturb derived_genomic_regions);
      # other arrays are represented by the marker plus shape/dtype metadata.
      out[path] = meta['values'].is_a?(Array) ? meta['values'].map(&:to_s) : [ARRAY_MARKER]
      out["#{path}#shape"] = [shape.join(',')] if shape.any?
      out["#{path}#dtype"] = [meta['dtype'].to_s] if meta['dtype'].present?
      out["#{path}#has_inf"] = [meta['has_inf'].to_s.downcase] if meta.key?('has_inf')
      out["#{path}#has_nan"] = [meta['has_nan'].to_s.downcase] if meta.key?('has_nan')
    end
  end
end
