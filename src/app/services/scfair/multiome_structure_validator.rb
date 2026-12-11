# frozen_string_literal: true

module Scfair
  # Structure of a paired RNA + ATAC dataset stored as .h5mu (schema_multiome.md), from the extract "multiome"
  # summary. The core obs, uns and obsm rules run on the global obs, uns and obsm, and the core var rules on
  # mod['rna'].var (the extract's var); this validator adds:
  # - the scope: every assay_ontology_term_id is a paired assay (else the .h5mu format does not apply);
  # - the MuData container and exactly the two modalities "rna" and "atac", each an AnnData object;
  # - mod obs indexes identical to the global obs index, and no core obs column in mod[...].obs;
  # - every core uns key in the global uns only, X_approximate_distribution in mod[...].uns only, and
  #   {column}_colors in the uns of the object whose obs holds the column (maintainer decision 8);
  # - single-modality embeddings in mod[...].obsm follow the core obsm rules;
  # - mod['atac'].var and raw.var follow the atac var rules (the var validators, run on the atac var).
  class MultiomeStructureValidator
    CHECK_ID = 'h5mu.structure'
    FILE_FORMAT_CHECK_ID = ExtractStructureValidator::FILE_FORMAT_CHECK_ID
    FORMAT = 'h5ad'
    EXAMPLES = 5

    def self.applies?(extract)
      extract.is_a?(Hash) && extract.dig('container', 'type').to_s == 'h5mu'
    end

    # lookup: EnsemblReferenceLookup for the atac var cross-field checks (default: a new one).
    def initialize(extract:, field_values:, resolver: nil, lookup: nil)
      @extract = extract || {}
      @field_values = field_values || {}
      @resolver = resolver
      @lookup = lookup
      @rules = Rules.multiome_extension_rules
      @multiome = @extract['multiome'].is_a?(Hash) ? @extract['multiome'] : {}
      @errors = []
      @warnings = []
      @valid_checks = []
    end

    def call
      return { errors: [], warnings: [], valid_checks: [] } unless self.class.applies?(@extract)

      validate_scope
      validate_root
      validate_modalities
      validate_obs
      validate_uns
      validate_modality_embeddings
      validate_atac_var
      { errors: @errors, warnings: @warnings, valid_checks: @valid_checks }
    end

    private

    def message(code, **kwargs)
      Rules.check_message(CHECK_ID, code, **kwargs)
    end

    def record(field, status, text, check_id: CHECK_ID)
      entry = { field: field, check_id: check_id, message: text }
      @errors << entry if status == 'failed'
      @warnings << entry if status == 'warning'
      @valid_checks << entry.merge(status: status)
    end

    def modalities
      Array(@multiome['modalities']).map(&:to_s)
    end

    def modality(name)
      block = (@multiome['modality'] || {})[name]
      block.is_a?(Hash) ? block : nil
    end

    def present_modalities
      required_modalities.select { |name| modality(name) }
    end

    def required_modalities
      @rules[:modalities]
    end

    def examples(values)
      list = Array(values).map(&:to_s)
      text = list.first(EXAMPLES).join(', ')
      list.size > EXAMPLES ? "#{text}, ..." : text
    end

    # schema_multiome.md Scope: all assay values are paired assays (descendants of both EFO:0010891 and
    # EFO:0008913, schema_atac.md); a .h5mu file holds such a dataset only.
    def validate_scope
      field = 'file_format.container'
      terms = SpatialAssayHelper.assay_terms(@field_values, FORMAT)
      if terms.empty?
        record(field, 'skipped', message('scope_skipped'), check_id: FILE_FORMAT_CHECK_ID)
        return
      end

      classes = AssayProjectTypeHelper.atac_assay_classes(terms, resolver: @resolver)
      not_paired = classes[:unpaired] + classes[:other]
      if not_paired.empty?
        record(field, 'passed', message('scope_passed', terms: examples(classes[:paired])), check_id: FILE_FORMAT_CHECK_ID)
      else
        record(field, 'failed', message('scope_failed', terms: examples(not_paired)), check_id: FILE_FORMAT_CHECK_ID)
      end
    end

    def validate_root
      encoding = @extract.dig('container', 'root_encoding_type').to_s
      if encoding == @rules[:root_encoding_type]
        record('h5mu.root', 'passed', message('root_passed'))
      else
        record('h5mu.root', 'failed', message('root_failed', found: encoding.presence || 'none'))
      end
    end

    def validate_modalities
      field = 'h5mu.modalities'
      missing = required_modalities - modalities
      extra = modalities - required_modalities
      not_anndata = present_modalities.reject { |name| modality(name)['encoding_type'].to_s == 'anndata' }
      problems = []
      problems << message('modalities_missing', names: missing.join(', ')) if missing.any?
      problems << message('modalities_extra', names: extra.join(', ')) if extra.any?
      problems << message('modalities_not_anndata', names: not_anndata.join(', ')) if not_anndata.any?
      if problems.any?
        problems.each { |text| record(field, 'failed', text) }
      else
        record(field, 'passed', message('modalities_passed'))
      end
    end

    # The obs index of each modality is the global obs index (same values, same order); the core obs columns
    # are in the global obs only.
    def validate_obs
      core_columns = Rules.required_obs_fields
      present_modalities.each do |name|
        block = modality(name)
        if block['obs_index_matches']
          record("h5mu.obs_index.#{name}", 'passed', message('obs_index_passed', modality: name))
        else
          record("h5mu.obs_index.#{name}", 'failed',
                 message('obs_index_failed', modality: name, n_mod: block['n_obs'].to_s.presence || 'none',
                                             n_global: @multiome['n_obs'].to_s.presence || 'none'))
        end

        copies = Array(block['obs_column_names']).map(&:to_s) & core_columns
        if copies.any?
          record("h5mu.obs_columns.#{name}", 'failed', message('obs_columns_failed', modality: name, columns: examples(copies)))
        else
          record("h5mu.obs_columns.#{name}", 'passed', message('obs_columns_passed', modality: name))
        end
      end
    end

    def core_uns_key?(key)
      key = key.to_s
      return false if @rules[:modality_uns_keys].include?(key)

      core_uns_keys.include?(key) || @rules[:core_uns_key_suffixes].any? { |suffix| key.end_with?(suffix) && key.size > suffix.size }
    end

    def core_uns_keys
      @core_uns_keys ||= (Rules.required_uns_fields + @rules[:core_uns_keys]).uniq
    end

    # Every core uns key (required or optional) in the global uns and not in mod[...].uns; the exceptions:
    # X_approximate_distribution, in mod[...].uns and not in the global uns, and {column}_colors for a column of
    # mod[m].obs that is not a global obs column, in mod[m].uns (a global one is the core rule's).
    def validate_uns
      global_keys = Array(@extract.dig('file_inventory', 'uns', 'top_level_keys')).map(&:to_s)
      modality_keys = @rules[:modality_uns_keys]
      misplaced = global_keys & modality_keys
      if misplaced.any?
        record('h5mu.uns.global', 'failed', message('uns_global_failed', keys: misplaced.join(', ')))
      else
        record('h5mu.uns.global', 'passed', message('uns_global_passed', keys: modality_keys.join(', ')))
      end

      present_modalities.each do |name|
        keys = Array(modality(name)['uns_keys']).map(&:to_s)
        column_keys, other_keys = keys.partition { |key| modality_column_key?(key) }
        core = other_keys.select { |key| core_uns_key?(key) }
        if core.any?
          record("h5mu.uns.#{name}", 'failed', message('uns_modality_failed', modality: name, keys: examples(core)))
        else
          record("h5mu.uns.#{name}", 'passed', message('uns_modality_passed', modality: name))
        end
        validate_modality_colors(name, column_keys)
        validate_approximate_distribution(name)
      end
    end

    def modality_column_key?(key)
      @rules[:modality_column_key_suffixes].any? { |suffix| key.end_with?(suffix) && key.size > suffix.size }
    end

    def column_of(key)
      suffix = @rules[:modality_column_key_suffixes].find { |candidate| key.end_with?(candidate) }
      key.delete_suffix(suffix)
    end

    def global_obs_columns
      @global_obs_columns ||= Array(@extract.dig('file_inventory', 'obs', 'column_names')).map(&:to_s)
    end

    # mod[m].uns['{column}_colors']: column MUST be a column of mod[m].obs and not a global obs column; the
    # placed keys then follow the core {column}_colors value rules (UnsOptionalKeysValidator on the modality).
    def validate_modality_colors(name, keys)
      return if keys.empty?

      field = "h5mu.uns.#{name}.colors"
      mod_columns = Array(modality(name)['obs_column_names']).map(&:to_s)
      placed = []
      keys.each do |key|
        column = column_of(key)
        if global_obs_columns.include?(column)
          record(field, 'failed', message('colors_global_column', modality: name, key: key, column: column))
        elsif !mod_columns.include?(column)
          record(field, 'failed', message('colors_unknown_column', modality: name, key: key, column: column))
        else
          placed << key
        end
      end
      return if placed.empty?

      validate_modality_color_values(name, field, placed, mod_columns)
    end

    def validate_modality_color_values(name, field, keys, mod_columns)
      block = modality(name)
      entries = block['uns_entries']
      unless entries.is_a?(Hash)
        record(field, 'warning', message('colors_not_verified', modality: name, keys: examples(keys)))
        return
      end

      inventory = {
        'uns' => { 'top_level_keys' => keys, 'entries' => entries.slice(*keys) },
        'obs' => { 'column_names' => mod_columns, 'category_counts' => block['obs_category_counts'] || {} }
      }
      field_values = FieldValuesFromExtract.call({ 'file_inventory' => inventory }, format: FORMAT)
      result = UnsOptionalKeysValidator.new(field_values: field_values, format: FORMAT).call
      failed = result[:errors].select { |entry| entry[:field].to_s.end_with?('.colors', '.non_empty') }
      if failed.any?
        failed.each { |entry| record(field, 'failed', message('colors_value_failed', modality: name, issues: entry[:message])) }
      else
        record(field, 'passed', message('colors_passed', modality: name, count: keys.size))
      end
    end

    def validate_approximate_distribution(name)
      key = Rules.uns_optional_rules[:approximate_distribution_key].to_s
      entry = (modality(name)['uns'] || {})[key]
      return unless entry.is_a?(Hash)

      allowed = Rules.uns_optional_rules[:approximate_distribution_values].map(&:to_s)
      value = entry['value'].to_s
      return if allowed.include?(value)

      record("h5mu.uns.#{name}.#{key}", 'failed',
             message('approximate_distribution_failed', modality: name, key: key, values: allowed.join(', '), found: value))
    end

    # Embeddings of one modality MAY be in mod[...].obsm and follow the core obsm rules.
    def validate_modality_embeddings
      present_modalities.each do |name|
        obsm = modality(name)['obsm']
        pairwise = modality(name).slice('obsp', 'varm', 'varp')
        next unless (obsm.is_a?(Hash) && obsm.any?) || pairwise.values.any? { |section| section.is_a?(Hash) && section.any? }

        obsm = {} unless obsm.is_a?(Hash)
        n_obs = modality(name)['n_obs'] || @multiome['n_obs']
        result = ExtractEmbeddingsValidator.new(
          extract: { 'obsm' => obsm, 'file_inventory' => { 'matrix' => { 'n_obs' => n_obs } } }.merge(pairwise),
          format: FORMAT, stale_warning: false
        ).call
        prefix = "mod/#{name}/"
        result[:errors].each do |entry|
          record("#{prefix}#{entry[:field]}", 'failed', "mod['#{name}']: #{entry[:message]}", check_id: 'h5ad.embeddings')
        end
        result[:warnings].each do |entry|
          record("#{prefix}#{entry[:field]}", 'warning', "mod['#{name}']: #{entry[:message]}", check_id: 'h5ad.embeddings')
        end
        next if result[:errors].any?

        record("#{prefix}obsm", 'passed', message('embeddings_passed', modality: name, count: obsm.size), check_id: 'h5ad.embeddings')
      end
    end

    # mod['atac'].var and raw.var: the atac var rules (schema_atac.md "var for ATAC features"), checked by the
    # var validators on a copy of the extract whose var and raw are those of mod['atac'].
    def validate_atac_var
      block = modality(@rules[:atac_modality])
      return unless block && block['var'].is_a?(Hash)

      field_values = FieldValuesFromExtract.call(atac_extract(block), format: FORMAT)
      results = [
        VarMetadataValidator.new(field_values: field_values, format: FORMAT, atac_features: true).call,
        VarIndexValidator.new(field_values: field_values, format: FORMAT).call,
        VarCrossFieldValidator.new(field_values: field_values, format: FORMAT, lookup: @lookup || EnsemblReferenceLookup.new,
                                   atac_features: true).call
      ]
      results.each do |result|
        Array(result[:errors]).each { |entry| @errors << atac_entry(entry) }
        Array(result[:warnings]).each { |entry| @warnings << atac_entry(entry) }
        Array(result[:valid_checks]).each { |entry| @valid_checks << atac_entry(entry) }
      end
    end

    def atac_extract(block)
      var = block['var']
      inventory = (@extract['file_inventory'] || {}).merge('var' => { 'column_names' => Array(var['column_names']) })
      @extract.merge(
        'file_inventory' => inventory,
        'var' => var.slice('columns', 'index'),
        'raw' => block['raw'].is_a?(Hash) ? block['raw'] : { 'present' => false },
        'matrices' => block['matrices']
      )
    end

    # Keeps the atac var results apart from the rna ones (same report categories, mod/atac/ field paths).
    def atac_entry(entry)
      entry = entry.to_h.transform_keys(&:to_sym)
      field = entry[:field].to_s
      entry.merge(
        field: "mod/#{@rules[:atac_modality]}/#{field}",
        check_id: entry[:check_id].presence || var_category(field),
        message: "mod['#{@rules[:atac_modality]}']: #{entry[:message]}"
      )
    end

    def var_category(field)
      return 'var.cross_field' if field.start_with?('var.cross_field')
      return 'var.index' if field.start_with?('var.index') || Rules.var_index_field?(field)

      'var.required'
    end
  end
end
