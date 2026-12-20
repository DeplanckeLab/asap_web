# frozen_string_literal: true

module Scfair
  # Cross-field checks between var gene metadata, var index, and uns organism / ensembl_release. For an unpaired
  # scATAC-seq dataset the var holds ATAC features (schema_atac.md "var for ATAC features"): the index and
  # feature_chromosome rules of the atac schema replace the gene rules.
  class VarCrossFieldValidator
    CHECK_PREFIX = 'var.cross_field'
    SERIES_SUFFIX = '#series'
    INDEX_FIELD = '_index'
    SPIKE_IN_BIOTYPE = 'spike-in'
    GENE_BIOTYPE = 'gene'
    EXAMPLE_LIMIT = 3
    # schema.md feature_type / feature_chromosome for spike-in features
    SPIKE_IN_EXPECTED = { 'feature_type' => 'synthetic', 'feature_chromosome' => 'na' }.freeze
    ANNOTATION_KEYS = { 'feature_type' => :biotype, 'feature_chromosome' => :chromosome }.freeze
    GENE_CHECKS = %w[feature_reference feature_name.index feature_type feature_chromosome index.release].freeze
    ATAC_CHECKS = %w[atac.index atac.feature_chromosome].freeze

    # gene_policy (Scfair::GenePolicy, project loom only): the scFAIR H5AD export leaves the genes not found in Ensembl
    # out, so the release check does not count them.
    # atac_features: true for mod['atac'].var of a .h5mu file (MultiomeStructureValidator); nil decides from the assays.
    # columns_only: only the checks of the feature columns, not those of the index alone nor of raw.var (the raw.var
    # values, RawVarValueValidator: the raw.var index is the var index).
    def initialize(field_values:, format:, lookup: EnsemblReferenceLookup.new, gene_policy: nil, atac_features: nil,
                   columns_only: false)
      @field_values = field_values || {}
      @format = format.to_s
      @columns_only = columns_only
      @gene_policy = @format == 'loom' && GenePolicy.valid?(gene_policy) ? gene_policy.to_s : nil
      @lookup = lookup
      @reference_policy = FeatureReferenceTaxonPolicy.new(remote_lookup: lookup)
      @atac = atac_features.nil? ? AssayProjectTypeHelper.atac_feature_var?(@field_values, @format) : atac_features
    end

    def call
      errors = []
      valid_checks = []

      organism_term = first_uns_value('organism_ontology_term_id')
      release = parse_ensembl_release

      if @atac
        unless @columns_only
          skip_checks(valid_checks, GENE_CHECKS, 'ATAC features (unpaired scATAC-seq): the gene rules do not apply')
          validate_atac_index(errors, valid_checks, organism_term, release)
        end
        validate_atac_feature_chromosome(errors, valid_checks)
      else
        skip_checks(valid_checks, ATAC_CHECKS, 'Applies to ATAC features (unpaired scATAC-seq) only') unless @columns_only
        validate_feature_reference(errors, valid_checks, organism_term)
        validate_feature_name_index(errors, valid_checks)
        validate_feature_annotation(errors, valid_checks, release)
        validate_var_index_release(errors, valid_checks, organism_term, release) unless @columns_only
      end
      validate_raw_var(errors, valid_checks) unless @columns_only

      { errors: errors, valid_checks: valid_checks }
    end

    private

    FILTERED_FIELD = 'feature_is_filtered'

    # schema.md var and raw.var (H5AD; Loom has no AnnData raw, see validate_loom_filtered):
    # - raw.var index MUST be identical to var index
    # - feature_is_filtered MUST NOT be in raw.var; the other feature_* columns are required there (the ATAC
    #   columns for ATAC features)
    # - the values of the raw.var feature columns follow the var rules (RawVarValueValidator)
    # - without a raw matrix, feature_is_filtered MUST be False for all features
    def validate_raw_var(errors, valid_checks)
      raw_check = "#{CHECK_PREFIX}.raw_var"
      filtered_check = "#{CHECK_PREFIX}.#{FILTERED_FIELD}"
      return validate_loom_filtered(errors, valid_checks, raw_check, filtered_check) if @format == 'loom'

      raw = @field_values[FieldValuesFromExtract::RAW_KEY]
      unless @format == 'h5ad' && raw.is_a?(Hash)
        record_skip(valid_checks, raw_check, 'raw.var checks apply to H5AD files (AnnData raw)')
        return
      end

      unless raw['present'] && raw['x_present']
        record_skip(valid_checks, raw_check, 'No AnnData raw matrix in this file')
        validate_filtered_without_raw(errors, valid_checks, filtered_check)
        return
      end

      raw_var = raw['var']
      unless raw_var.is_a?(Hash)
        record_failure(errors, valid_checks, check_id: raw_check, message: 'raw.X is present but raw.var is missing')
        return
      end

      columns = Array(raw_var['column_names']).map(&:to_s)
      issues = []
      issues << 'raw.var index MUST be identical to the var index' unless raw_var['index_matches_var'] == true
      issues << "#{FILTERED_FIELD} MUST NOT be present in raw.var" if columns.include?(FILTERED_FIELD)
      missing = required_var_fields - [FILTERED_FIELD] - columns
      issues << "raw.var is missing required columns: #{missing.join(', ')}" if missing.any?

      if issues.any?
        record_failure(errors, valid_checks, check_id: raw_check, message: issues.join('; '))
      else
        record_pass(valid_checks, raw_check, "raw.var matches var (#{raw_var['n_vars']} features) and carries the required feature columns")
      end

      validate_filtered_against_matrices(errors, valid_checks, filtered_check)

      values = RawVarValueValidator.new(field_values: @field_values, format: @format, lookup: @lookup, atac_features: @atac,
                                        var_checks: valid_checks).call
      errors.concat(values[:errors])
      valid_checks.concat(values[:valid_checks])
    end

    # A Loom file has no raw.var, but ASAP's H5AD export copies /row_attrs/feature_is_filtered to var unchanged, so
    # the feature_is_filtered rules apply to the Loom matrices that take the X and raw.X roles (/attrs/anndata_mapping,
    # or the Loom convention: /matrix is X and there is no raw.X).
    def validate_loom_filtered(errors, valid_checks, raw_check, filtered_check)
      record_skip(valid_checks, raw_check, 'raw.var checks apply to H5AD files (AnnData raw)')
      roles = @field_values[FieldValuesFromExtract::MATRIX_ROLES_KEY]
      unless roles.is_a?(Array)
        record_warning(valid_checks, filtered_check,
                       "Not verified: #{FILTERED_FIELD} against the Loom matrices (the extract lists no matrices); " \
                       're-run the check to verify it')
        return
      end

      if roles.include?('raw/X')
        validate_filtered_against_matrices(errors, valid_checks, filtered_check)
      else
        validate_filtered_without_raw(errors, valid_checks, filtered_check)
      end
    end

    # Required var and raw.var columns: the ATAC feature columns for ATAC features (an unpaired .h5ad, or
    # mod['atac'] of a .h5mu file: atac_features), else the core gene columns.
    def required_var_fields
      fields = @atac ? Rules.atac_extension_rules[:var_required_fields] : Rules.required_var_fields
      fields.map(&:to_s)
    end

    def validate_filtered_without_raw(errors, valid_checks, check_id)
      values = series_values(FILTERED_FIELD)
      if values.empty?
        record_skip(valid_checks, check_id, "#{FILTERED_FIELD} values not available")
        return
      end

      filtered = values.count { |value| SpatialAssayHelper.truthy?(value) }
      if filtered.positive?
        record_failure(
          errors, valid_checks,
          check_id: check_id,
          message: "#{FILTERED_FIELD} MUST be False for all features when no raw matrix is present (#{filtered} of #{values.size} are True)"
        )
      else
        record_pass(valid_checks, check_id, "#{FILTERED_FIELD} is False for all #{values.size} features (no raw matrix)")
      end
    end

    def validate_feature_reference(errors, valid_checks, organism_term)
      check_id = "#{CHECK_PREFIX}.feature_reference"
      rows = paired_var_rows(%w[feature_biotype feature_reference])
      if rows.empty?
        validate_feature_reference_aggregate(errors, valid_checks, check_id, organism_term)
        return
      end

      results = rows.map { |row| feature_reference_issue(row, organism_term) }
      issues = results.grep(String)

      if issues.any?
        message = build_failure_message(
          summary: 'feature_reference must use an allowed NCBITaxon lineage for each feature biotype',
          failed_count: issues.size,
          total_count: rows.size,
          examples: issues
        )
        record_failure(errors, valid_checks, check_id:, message:)
        return
      end

      unverified = results.count(:not_verified)
      message = "feature_reference values match schema reference taxa (#{rows.size - unverified} features checked)"
      if unverified.positive?
        record_warning(valid_checks, check_id, "#{message}; #{unverified} #{unverified == 1 ? 'feature' : 'features'}: " \
                                               "lineage not verified (NCBI taxonomy not loaded in ASAP)")
      else
        record_pass(valid_checks, check_id, message)
      end
    end

    # An issue message, nil when the row passes, or :not_verified when ASAP cannot decide the lineage of the term.
    def feature_reference_issue(row, organism_term)
      biotype = row['feature_biotype'].to_s
      reference = row['feature_reference'].to_s
      return nil if reference.blank?

      lineage_unverified = false
      unless @lookup.allowed_feature_reference?(reference, biotype:)
        unless biotype != SPIKE_IN_BIOTYPE && @reference_policy.lineage_unverifiable?(reference)
          return @reference_policy.rejection_message(reference, biotype:) ||
                 "#{reference}: not an allowed feature_reference for feature_biotype #{biotype.inspect}"
        end

        lineage_unverified = true
      end

      # Genes come from the organism annotation, or from SARS-CoV-2 (schema.md var index / feature_reference)
      if biotype == GENE_BIOTYPE && organism_term.present? && reference != organism_term && reference != covid_taxon
        return "#{reference}: gene feature_reference must match organism_ontology_term_id (#{organism_term}), " \
               "or be #{covid_taxon} for SARS-CoV-2 genes"
      end

      lineage_unverified ? :not_verified : nil
    end

    def validate_feature_reference_aggregate(errors, valid_checks, check_id, organism_term)
      references = values_for_var('feature_reference')
      biotypes = values_for_var('feature_biotype')

      if references.empty?
        record_skip(valid_checks, check_id, 'feature_reference not available for cross-field check')
        return
      end

      unexpected = references.reject { |reference| @reference_policy.allowed_gene_reference?(reference) || reference == EnsemblReferenceLookup::SPIKE_IN_TAXON }
      unverified = unexpected.select { |reference| @reference_policy.lineage_unverifiable?(reference) }
      unexpected -= unverified
      if unexpected.any?
        message = "feature_reference must use an allowed NCBITaxon lineage (#{Rules.feature_reference_policy_requirement_text}; unexpected: #{unexpected.first(3).join(', ')})"
        record_failure(errors, valid_checks, check_id:, message:)
        return
      end

      if organism_term.present? && biotypes.include?(GENE_BIOTYPE) && references.include?(organism_term) == false
        record_failure(errors, valid_checks, check_id:, message: "feature_reference must include #{organism_term} when feature_biotype contains gene")
        return
      end

      if biotypes.include?(SPIKE_IN_BIOTYPE) && references.exclude?(EnsemblReferenceLookup::SPIKE_IN_TAXON)
        record_failure(errors, valid_checks, check_id:, message: "feature_reference must include #{EnsemblReferenceLookup::SPIKE_IN_TAXON} when feature_biotype contains spike-in")
        return
      end

      if unverified.any?
        record_warning(valid_checks, check_id, "feature_reference lineage not verified for #{unverified.first(3).join(', ')} " \
                                               '(NCBI taxonomy not loaded in ASAP)')
      else
        record_pass(valid_checks, check_id, 'feature_reference values match allowed NCBITaxon lineages')
      end
    end

    def validate_feature_name_index(errors, valid_checks)
      check_id = "#{CHECK_PREFIX}.feature_name.index"
      rows = paired_var_rows(%w[feature_biotype feature_reference feature_name] + [INDEX_FIELD])
      if rows.empty?
        record_skip(valid_checks, check_id, 'Row-level feature_name and var index series not available')
        return
      end

      release = parse_ensembl_release
      if release.blank?
        if genebuild_release
          record_warning(valid_checks, check_id, "feature_name not verified: #{genebuild_release_reason}")
        else
          record_skip(valid_checks, check_id, 'ensembl_release not set; cannot verify feature_name against gene reference')
        end
        return
      end

      preload_release_gene_names(rows, release)

      results = rows.map { |row| feature_name_index_issue(row, release:) }
      issues = results.grep(String)
      # Genes ASAP holds in no gene table (an Ensembl species it does not hold, or no gene database): not verified.
      unchecked = results.count(:not_verified)
      names_unverified = rows.each_index.count do |i|
        results[i] != :not_verified && gene_name_from_current_genes?(rows[i], release)
      end

      if issues.any?
        message = build_failure_message(
          summary: 'feature_name must match the gene reference for var index (gene_name when assigned, otherwise the index identifier)',
          failed_count: issues.size,
          total_count: rows.size,
          examples: issues
        )
        record_failure(errors, valid_checks, check_id:, message:)
        return
      end

      message = "feature_name values match var index per schema (#{rows.size - unchecked} features checked)"
      notes = []
      if names_unverified.positive?
        notes << "#{names_unverified} gene #{names_unverified == 1 ? 'name' : 'names'} compared with ASAP's current gene " \
                 "names, not verified against Ensembl release #{release} (gene tables of the release not available in ASAP)"
      end
      if unchecked.positive?
        notes << "#{unchecked} gene #{unchecked == 1 ? 'name' : 'names'} not verified (genes not in ASAP's reference genes " \
                 "for #{first_uns_value('organism_ontology_term_id').presence || 'the organism'})"
      end
      if notes.empty?
        record_pass(valid_checks, check_id, message)
      else
        record_warning(valid_checks, check_id, "#{message}; #{notes.join('; ')}")
      end
    end

    # A gene row whose expected name came from ASAP's current gene table: the gene tables of its annotation
    # release are not in ASAP (EnsemblReferenceLookup#expected_feature_name then falls back to the current name).
    def gene_name_from_current_genes?(row, release)
      return false unless row['feature_biotype'].to_s == GENE_BIOTYPE
      return false if row['feature_name'].to_s.blank? || row[INDEX_FIELD].to_s.blank?
      return false if VarIndexValidator.unknown_id?(row[INDEX_FIELD])

      reference = row['feature_reference'].presence || first_uns_value('organism_ontology_term_id')
      return false if reference.blank?

      ensembl_id = VarIndexValidator.made_unique_base(row[INDEX_FIELD]) || row[INDEX_FIELD]
      gene_release = annotation_release(reference, release)
      # Gene tables of the release read for this ID: the expected name is the release's (or the index), not ASAP's.
      if @lookup.respond_to?(:release_tables_read?) &&
         @lookup.release_tables_read?(feature_reference: reference, ensembl_id: ensembl_id, release: gene_release)
        return false
      end

      @lookup.gene_annotation_at_release(feature_reference: reference, ensembl_id: ensembl_id, release: gene_release).blank?
    end

    # ensembl_release as a genebuild date "YYYY_MM" (species only on the new Ensembl platform), or nil.
    def genebuild_release
      raw = first_uns_value('ensembl_release')
      UnsEnsemblValidator.genebuild_date?(raw) ? raw : nil
    end

    def genebuild_release_reason
      "ensembl_release #{genebuild_release.inspect} is a genebuild date (new Ensembl platform); ASAP has no gene tables for it"
    end

    # An issue message, nil when the name matches, or :not_verified when ASAP holds the gene in no gene table.
    def feature_name_index_issue(row, release: nil)
      biotype = row['feature_biotype'].to_s
      reference = row['feature_reference'].to_s
      name = row['feature_name'].to_s
      index_id = row[INDEX_FIELD].to_s
      return nil if name.blank?
      # A gene not found in Ensembl has no reference name; the var index and release checks report it once
      return nil if VarIndexValidator.unknown_id?(index_id)

      case biotype
      when SPIKE_IN_BIOTYPE
        return "#{index_id.presence || name}: spike-in var index must be an ERCC identifier" unless index_id.start_with?('ERCC-')
        return "#{index_id}: spike-in feature_reference must be #{EnsemblReferenceLookup::SPIKE_IN_TAXON}" unless reference == EnsemblReferenceLookup::SPIKE_IN_TAXON

        expected = @lookup.spike_in_feature_name_for_index(index_id)
        return "#{index_id}: feature_name must be #{expected.inspect} (got #{name.inspect})" unless name == expected

        nil
      when GENE_BIOTYPE
        return "#{name}: gene row requires var index identifier" if index_id.blank?
        return "#{index_id}: feature_reference is required to resolve expected gene_name" if reference.blank?

        expected = @lookup.expected_feature_name(
          feature_reference: reference,
          index_id: VarIndexValidator.made_unique_base(index_id) || index_id,
          biotype: biotype,
          release: annotation_release(reference, release)
        )
        return :not_verified if expected.nil?
        return "#{index_id}: feature_name must be #{expected.inspect} (got #{name.inspect})" unless name == expected

        nil
      else
        return "#{name}: feature_biotype #{biotype.inspect} is not gene or spike-in" if biotype.present?

        nil
      end
    end

    # Reads the gene names, types and sequence names of every gene feature once, per annotation (organism at
    # ensembl_release; SARS-CoV-2 genes at the SARS-CoV-2 annotation release).
    def preload_release_gene_names(_rows, release)
      return if release.blank? || @preloaded

      @preloaded = true
      rows = paired_var_rows(['feature_biotype', 'feature_reference', INDEX_FIELD])
      organism = first_uns_value('organism_ontology_term_id')
      gene_rows = rows.select { |row| row['feature_biotype'] == GENE_BIOTYPE && !VarIndexValidator.unknown_id?(row[INDEX_FIELD]) }
      gene_rows.group_by { |row| row['feature_reference'].presence || organism }.each do |reference, group|
        next if reference.blank?

        gene_ids = group.filter_map { |row| VarIndexValidator.made_unique_base(row[INDEX_FIELD]) || row[INDEX_FIELD].presence }.uniq
        next if gene_ids.empty?

        @lookup.preload_release_gene_names(
          feature_reference: reference,
          release: annotation_release(reference, release),
          ensembl_ids: gene_ids
        )
      end
    end

    # schema.md feature_type and feature_chromosome: spike-ins "synthetic" and "na"; genes the gene type and the
    # Ensembl sequence name of their annotation (a "chr" prefix of that name may be removed). Gene rows are
    # compared only when ASAP holds the gene tables of that annotation release.
    def validate_feature_annotation(errors, valid_checks, release)
      ANNOTATION_KEYS.each_key do |field_name|
        validate_feature_annotation_field(errors, valid_checks, field_name, release)
      end
    end

    def validate_feature_annotation_field(errors, valid_checks, field_name, release)
      check_id = "#{CHECK_PREFIX}.#{field_name}"
      rows = paired_var_rows(['feature_biotype', 'feature_reference', field_name, INDEX_FIELD])
      if rows.empty?
        record_skip(valid_checks, check_id, "Row-level #{field_name}, feature_biotype and var index series not available")
        return
      end

      preload_release_gene_names(rows, release)
      issues = []
      spike_ins = 0
      genes_checked = 0
      genes_unverified = 0
      rows.each do |row|
        value = row[field_name]
        case row['feature_biotype']
        when SPIKE_IN_BIOTYPE
          spike_ins += 1
          expected = SPIKE_IN_EXPECTED[field_name]
          issues << "#{row[INDEX_FIELD]}: spike-in #{field_name} must be #{expected.inspect} (got #{value.inspect})" unless value == expected
        when GENE_BIOTYPE
          next if VarIndexValidator.unknown_id?(row[INDEX_FIELD])

          expected = gene_annotation_value(row, field_name, release)
          if expected.nil?
            genes_unverified += 1
            next
          end

          genes_checked += 1
          issues << "#{row[INDEX_FIELD]}: #{field_name} must be #{expected.inspect} (got #{value.inspect})" unless annotation_match?(field_name, value, expected)
        end
      end

      if issues.any?
        message = build_failure_message(
          summary: "#{field_name} must follow the schema (spike-ins: #{SPIKE_IN_EXPECTED[field_name].inspect}; genes: " \
                   "the #{field_name == 'feature_type' ? 'gene type' : 'Ensembl sequence name'} at the annotation release)",
          failed_count: issues.size,
          total_count: spike_ins + genes_checked,
          examples: issues
        )
        record_failure(errors, valid_checks, check_id:, message:)
        return
      end

      # Genes ASAP cannot check are a "not verified" warning (maintainer decision 8), except when ensembl_release
      # is missing or malformed: the core uns checks report that error.
      unverified_note = if genes_unverified.positive?
                          reason = if genebuild_release then genebuild_release_reason
                                   elsif release.blank? then 'ensembl_release not set'
                                   else 'gene tables of the annotation release not available in ASAP'
                                   end
                          "#{genes_unverified} gene #{genes_unverified == 1 ? 'feature' : 'features'} not verified (#{reason})"
                        end
      not_verified = genes_unverified.positive? && (release.present? || genebuild_release)
      if spike_ins.zero? && genes_checked.zero?
        if not_verified
          record_warning(valid_checks, check_id, "#{field_name}: #{unverified_note}")
        else
          record_skip(valid_checks, check_id, unverified_note || "No gene or spike-in features to verify for #{field_name}")
        end
        return
      end

      message = "#{field_name} values match the schema (#{spike_ins} spike-ins and #{genes_checked} genes checked)"
      message += "; #{unverified_note}" if unverified_note
      not_verified ? record_warning(valid_checks, check_id, message) : record_pass(valid_checks, check_id, message)
    end

    def gene_annotation_value(row, field_name, release)
      return nil if release.blank?

      reference = row['feature_reference'].presence || first_uns_value('organism_ontology_term_id')
      ensembl_id = VarIndexValidator.made_unique_base(row[INDEX_FIELD]) || row[INDEX_FIELD]
      annotation = @lookup.gene_annotation_at_release(
        feature_reference: reference,
        ensembl_id: ensembl_id,
        release: annotation_release(reference, release)
      )
      annotation&.dig(ANNOTATION_KEYS[field_name]).presence
    end

    def annotation_match?(field_name, value, expected)
      return true if value == expected
      return false unless field_name == 'feature_chromosome'

      self.class.sequence_name_match?(value, expected)
    end

    # schema.md feature_chromosome: the Ensembl sequence name verbatim; the only change allowed is the removal
    # of a "chr" prefix.
    def self.sequence_name_match?(value, ensembl_name)
      value == ensembl_name || (ensembl_name.start_with?('chr') && value == ensembl_name.delete_prefix('chr'))
    end

    # schema_atac.md var index: unique "CHROM:START-END", 0-based half-open, START and END unsigned without
    # leading zeros, END > START, CHROM a sequence name of the Ensembl genome FASTA of the declared organism,
    # release and assembly and END <= its length ("Chromosome names and lengths"). Without that sequence list in
    # ASAP the names and lengths are not verified (a warning). Uniqueness: var.index.
    def validate_atac_index(errors, valid_checks, organism_term, release)
      check_id = "#{CHECK_PREFIX}.atac.index"
      ids = var_index_ids
      if ids.empty?
        record_skip(valid_checks, check_id, 'Var index identifiers not available for ATAC feature check')
        return
      end

      rules = Rules.atac_extension_rules
      assembly = first_uns_value('ensembl_assembly')
      # A genebuild-date release ("YYYY_MM") has no Ensembl release FASTA: the names stay unverified
      sequences = if organism_term.present? && release
                    @lookup.genome_sequences_at_release(organism_term: organism_term, release: release, assembly: assembly)
                  end
      lengths = sequences&.lengths
      # Ensembl names that start with "chr" may be written without it (same rule as feature_chromosome)
      chr_stripped = lengths&.keys&.select { |name| name.start_with?('chr') }&.to_h { |name| [name.delete_prefix('chr'), name] }
      issues = ids.filter_map { |feature_id| atac_index_issue(feature_id, rules, lengths, chr_stripped) }
      if issues.any?
        summary = "ATAC var index must be CHROM:START-END (e.g. #{rules[:var_index_example]}; 0-based half-open, " \
                  'START and END without leading zeros, END > START'
        summary += sequences ? ", CHROM a sequence name of #{sequences.fasta} and END at most its length)" : ')'
        message = build_failure_message(summary: summary, failed_count: issues.size, total_count: ids.size, examples: issues)
        record_failure(errors, valid_checks, check_id:, message:)
        return
      end

      if sequences
        record_pass(valid_checks, check_id, "ATAC var index valid (#{ids.size} features); CHROM and END checked against " \
                                            "the sequences of #{sequences.fasta} (Ensembl release #{release})")
      else
        message = "ATAC var index format valid (#{ids.size} features); CHROM names and END not verified: " \
                  "#{EnsemblReferenceLookup.sequence_list_missing_message(organism_term, first_uns_value('ensembl_release'), assembly)}"
        valid_checks << { field: check_id, status: 'warning', message: message }
      end
    end

    def atac_index_issue(feature_id, rules, lengths, chr_stripped)
      match = feature_id.match(rules[:var_index_pattern])
      return "#{feature_id}: not CHROM:START-END" unless match

      chrom = match[1]
      start = match[2].to_i
      stop = match[3].to_i
      return "#{feature_id}: END must be greater than START" unless stop > start
      return nil unless lengths

      name = lengths.key?(chrom) ? chrom : chr_stripped[chrom]
      return "#{feature_id}: #{chrom} is not a sequence name of the assembly" unless name

      length = lengths[name].to_i
      return "#{feature_id}: END exceeds the length of #{chrom} (#{length})" if stop > length

      nil
    end

    # schema_atac.md feature_chromosome: the CHROM part of the index of the same feature.
    def validate_atac_feature_chromosome(errors, valid_checks)
      check_id = "#{CHECK_PREFIX}.atac.feature_chromosome"
      rows = paired_var_rows(['feature_chromosome', INDEX_FIELD])
      if rows.empty?
        record_skip(valid_checks, check_id, 'Row-level feature_chromosome and var index series not available')
        return
      end

      pattern = Rules.atac_extension_rules[:var_index_pattern]
      issues = rows.filter_map do |row|
        chrom = row[INDEX_FIELD][pattern, 1]
        next if chrom.nil? # reported by var.cross_field.atac.index
        next if row['feature_chromosome'] == chrom

        "#{row[INDEX_FIELD]}: feature_chromosome must be #{chrom.inspect} (got #{row['feature_chromosome'].inspect})"
      end

      if issues.any?
        message = build_failure_message(
          summary: 'feature_chromosome must be the CHROM part of the ATAC var index',
          failed_count: issues.size,
          total_count: rows.size,
          examples: issues
        )
        record_failure(errors, valid_checks, check_id:, message:)
        return
      end

      record_pass(valid_checks, check_id, "feature_chromosome matches the CHROM part of the var index (#{rows.size} features checked)")
    end

    def validate_var_index_release(errors, valid_checks, organism_term, release)
      check_id = "#{CHECK_PREFIX}.index.release"

      if release.blank?
        if genebuild_release
          record_warning(valid_checks, check_id, "var index gene identifiers not verified: #{genebuild_release_reason}")
        else
          record_skip(valid_checks, check_id, 'ensembl_release not set; cannot verify var index gene identifiers against the annotation release')
        end
        return
      end

      tax_id = extract_tax_id(organism_term)
      if tax_id.blank?
        record_skip(valid_checks, check_id, 'organism_ontology_term_id missing or invalid')
        return
      end

      remote_organism = @lookup.remote_organism_for_tax_id(tax_id)
      unless remote_organism
        record_warning(valid_checks, check_id, "var index gene identifiers not verified: ASAP reference genes unavailable for #{organism_term}")
        return
      end

      ids = var_index_ids
      if ids.empty?
        record_skip(valid_checks, check_id, 'Var index identifiers not available for cross-field check')
        return
      end

      all_gene_ids = ids.reject { |feature_id| feature_id.start_with?('ERCC-') }
      if all_gene_ids.empty?
        record_skip(valid_checks, check_id, 'No gene var index identifiers available to verify')
        return
      end

      # Genes not found in Ensembl (UNKNOWN_ID) are reported once, not as one "not in ASAP genes" line each; a repeat
      # renamed by the H5AD export (ENSG...-1) is checked as the Ensembl ID it stands for.
      unknown_ids, gene_ids = all_gene_ids.partition { |feature_id| VarIndexValidator.unknown_id?(feature_id) }
      lookup_id = ->(feature_id) { VarIndexValidator.made_unique_base(feature_id) || feature_id }
      # SARS-CoV-2 genes (feature_reference NCBITaxon:2697049) are looked up in the SARS-CoV-2 annotation
      covid_ids, gene_ids = gene_ids.partition { |feature_id| covid_index_ids.include?(feature_id) }

      issues = []
      left_out = @gene_policy && unknown_ids.any?
      if unknown_ids.any? && !left_out
        # A project loom: the scFAIR H5AD export leaves them out once the owner chooses the gene handling.
        hint = @format == 'loom' ? '; choose "Genes sharing an Ensembl ID" in the scFAIR-compliant H5AD box to leave them out of the export' : ''
        issues << "#{unknown_ids.size} #{unknown_ids.size == 1 ? 'gene' : 'genes'} not found in Ensembl (#{VarIndexValidator::UNKNOWN_ID})#{hint}"
      end
      covid_organism = covid_ids.any? ? @lookup.remote_organism_for_tax_id(extract_tax_id(covid_taxon)) : nil
      groups = [[gene_ids, remote_organism, release]]
      groups << [covid_ids, covid_organism, EnsemblReferenceLookup::COVID_ANNOTATION_RELEASE] if covid_organism

      groups.each do |ids_in_group, organism, group_release|
        next if ids_in_group.empty?

        statuses = @lookup.gene_statuses_at_release(
          organism_id: organism.id,
          release: group_release,
          ensembl_ids: ids_in_group.map(&lookup_id).uniq
        )
        ids_in_group.each do |feature_id|
          ensembl_id = @lookup.normalize_ensembl_id(lookup_id.call(feature_id))
          status = statuses[ensembl_id] || :not_found
          case status
          when :not_found
            issues << "#{feature_id} (not in ASAP genes)"
          when :too_new, :deprecated
            issues << "#{feature_id} (not present at Ensembl release #{group_release})"
          when :unavailable
            record_warning(valid_checks, check_id, 'var index gene identifiers not verified: ASAP reference gene database unavailable')
            return
          end
        end
      end
      covid_note = if covid_ids.any? && covid_organism.nil?
                     "; #{covid_ids.size} SARS-CoV-2 #{covid_ids.size == 1 ? 'gene' : 'genes'} not verified " \
                       '(no SARS-CoV-2 annotation in ASAP)'
                   elsif covid_ids.any?
                     "; #{covid_ids.size} SARS-CoV-2 #{covid_ids.size == 1 ? 'gene' : 'genes'} checked in the SARS-CoV-2 " \
                       "annotation (release #{EnsemblReferenceLookup::COVID_ANNOTATION_RELEASE})"
                   end

      if issues.any?
        # The unknown genes are one summary line but count as features
        failed_count = issues.size + (unknown_ids.any? && !left_out ? unknown_ids.size - 1 : 0)
        message = build_failure_message(
          summary: "var index gene identifiers must exist for the dataset organism at ensembl_release #{release}",
          failed_count: failed_count,
          total_count: all_gene_ids.size,
          examples: issues
        )
        record_failure(errors, valid_checks, check_id:, message:)
        return
      end

      note = left_out ? "; #{unknown_ids.size} #{unknown_ids.size == 1 ? 'gene' : 'genes'} not found in Ensembl, left out of the scFAIR H5AD" : ''
      message = "Var index identifiers are known for the organism at Ensembl release #{release} (#{gene_ids.size} features checked#{note})#{covid_note}"
      # SARS-CoV-2 genes that ASAP cannot look up are not verified: a warning (maintainer decision 8)
      covid_ids.any? && covid_organism.nil? ? record_warning(valid_checks, check_id, message) : record_pass(valid_checks, check_id, message)
    end

    # Var index values of the gene features whose feature_reference is SARS-CoV-2.
    def covid_index_ids
      @covid_index_ids ||= paired_var_rows(['feature_biotype', 'feature_reference', INDEX_FIELD])
                           .select { |row| row['feature_biotype'] != SPIKE_IN_BIOTYPE && row['feature_reference'] == covid_taxon }
                           .map { |row| row[INDEX_FIELD] }
                           .to_set
    end

    def covid_taxon
      @covid_taxon ||= EnsemblReferenceLookup.covid_taxon
    end

    # Release of the annotation a feature comes from (SARS-CoV-2 genes: the SARS-CoV-2 annotation)
    def annotation_release(reference, release)
      reference.to_s == covid_taxon ? EnsemblReferenceLookup::COVID_ANNOTATION_RELEASE : release
    end

    def paired_var_rows(fields)
      series = fields.map { |field| [field, series_values(field)] }.to_h
      return [] if series.values.any?(&:empty?)

      length = series.values.map(&:length).min
      (0...length).map do |index|
        fields.index_with { |field| series[field][index].to_s.strip }
      end
    end

    def build_failure_message(summary:, failed_count:, total_count:, examples:)
      noun = failed_count == 1 ? 'feature' : 'features'
      count_label = total_count ? "#{failed_count} of #{total_count}" : failed_count.to_s
      message = "#{summary}: #{count_label} #{noun} failed"
      sample = Array(examples).first(EXAMPLE_LIMIT)
      return message if sample.empty?

      suffix = failed_count > EXAMPLE_LIMIT ? '; ...' : ''
      "#{message} (examples: #{sample.join('; ')}#{suffix})"
    end

    # schema.md feature_is_filtered, with raw.X: a feature flagged True MUST have only zeros in X; a feature with
    # only zeros in X but not in raw.X MUST be flagged True. The extractor lists the all-zero features of X and raw.X.
    def validate_filtered_against_matrices(errors, valid_checks, check_id)
      values = series_values(FILTERED_FIELD)
      if values.empty?
        record_skip(valid_checks, check_id, "#{FILTERED_FIELD} values not available")
        return
      end

      zeros = @field_values[FieldValuesFromExtract::ZERO_FEATURES_KEY]
      unless zeros.is_a?(Hash) && zeros['X'].is_a?(Array) && zeros['raw/X'].is_a?(Array)
        record_warning(valid_checks, check_id,
                       "Not verified: #{FILTERED_FIELD} against X and raw.X (the extract holds no all-zero feature " \
                       'summary, or a matrix was unreadable); re-run the check to verify it')
        return
      end

      x_zero = zeros['X'].to_set
      raw_zero = zeros['raw/X'].to_set
      ids = series_values(INDEX_FIELD)
      label = ->(row) { ids[row].presence || "feature #{row}" }
      flagged_nonzero = []
      unflagged_zero = []
      values.each_with_index do |value, row|
        # A project loom: the scFAIR H5AD export leaves the genes not found in Ensembl out (GenePolicy).
        next if @gene_policy && VarIndexValidator.unknown_id?(ids[row].to_s)

        if SpatialAssayHelper.truthy?(value)
          flagged_nonzero << row unless x_zero.include?(row)
        elsif x_zero.include?(row) && !raw_zero.include?(row)
          unflagged_zero << row
        end
      end

      issues = []
      if flagged_nonzero.any?
        issues << "#{flagged_nonzero.size} features with #{FILTERED_FIELD} True have non-zero values in X " \
                  "(e.g. #{flagged_nonzero.first(3).map(&label).join(', ')}): a filtered feature MUST be 0 in every cell of X"
      end
      if unflagged_zero.any?
        issues << "#{unflagged_zero.size} features are all zeros in X but not in raw.X and have #{FILTERED_FIELD} False " \
                  "(e.g. #{unflagged_zero.first(3).map(&label).join(', ')}): such a feature MUST be flagged True"
      end
      if issues.any?
        record_failure(errors, valid_checks, check_id: check_id, message: issues.join('; '))
      else
        record_pass(valid_checks, check_id,
                    "#{FILTERED_FIELD} matches X and raw.X (#{values.count { |v| SpatialAssayHelper.truthy?(v) }} of #{values.size} features filtered)")
      end
    end

    def var_index_ids
      Array(VarIndexSeries.resolve(@field_values, @format)&.dig(:values)).map(&:to_s).map(&:strip).reject(&:blank?)
    end

    # The var index series is read where the extract stores it (H5AD var/_index, Loom /row_attrs/Accession).
    def series_values(field_name)
      return Array(VarIndexSeries.resolve(@field_values, @format)&.dig(:values)) if field_name == INDEX_FIELD

      key = "#{var_path(field_name)}#{SERIES_SUFFIX}"
      Array(@field_values[key] || @field_values[key.to_sym]).map(&:to_s)
    end

    def skip_checks(valid_checks, names, message)
      names.each { |name| record_skip(valid_checks, "#{CHECK_PREFIX}.#{name}", message) }
    end

    def values_for_var(field_name)
      Array(@field_values[var_path(field_name)] || @field_values[var_path(field_name).to_sym])
        .map(&:to_s).map(&:strip).reject(&:blank?)
    end

    def parse_ensembl_release
      raw = first_uns_value('ensembl_release')
      return nil if raw.blank?
      return nil unless raw.match?(/\A\d+\z/)

      raw.to_i
    end

    def first_uns_value(name)
      path = Rules.field_path(@format, :uns, name)
      Array(@field_values[path] || @field_values[path.to_sym]).first.to_s.strip.presence
    end

    def extract_tax_id(term_id)
      match = term_id.to_s.match(/\ANCBITaxon:(\d+)\z/)
      return nil unless match

      match[1].to_i
    end

    def var_path(field_name)
      Rules.field_path(@format, :var, field_name)
    end

    def record_pass(valid_checks, field, message)
      valid_checks << { field: field, status: 'passed', message: message }
    end

    def record_skip(valid_checks, field, message)
      valid_checks << { field: field, status: 'skipped', message: message }
    end

    # A rule ASAP cannot verify for lack of data (the compliance report promotes it to a warning).
    def record_warning(valid_checks, field, message)
      valid_checks << { field: field, status: 'warning', message: message }
    end

    def record_failure(errors, valid_checks, check_id:, message:)
      errors << { field: check_id, message: message }
      valid_checks << { field: check_id, status: 'failed', message: message }
    end
  end
end
