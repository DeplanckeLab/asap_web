# frozen_string_literal: true

module Scfair
  class PerturbExtensionValidator
    ID_FORBIDDEN_CHARS = /[\s\/",]/.freeze
    PROTOSPACER_SEQUENCE = /\A[ACGT]+\z/.freeze
    PAM_VALUE = /\A3' [ABCDGHKMNRSTVWY]+\z/.freeze
    # schema_perturb.md derived_genomic_regions: "SEQUENCE_ID:START-END(STRAND)", START and END unsigned
    # integers without leading zeros, START >= 1 and END > START (1-based, fully closed). SEQUENCE_ID is a
    # sequence name of the reference genome FASTA (no ':' and no whitespace), checked with END <= its length
    # against ASAP's sequence list of the declared organism, release and assembly when ASAP holds it.
    DERIVED_REGION = /\A([^:\s]+):([1-9]\d*)-([1-9]\d*)\([+-]\)\z/.freeze
    REGIONS_CHECK = 'extension.perturb.derived_genomic_regions'
    # schema_perturb.md intended_features keys: "Version numbers MUST be removed from the gene_id if it is
    # prefixed with "ENS"".
    VERSIONED_ENSEMBL_ID = /\AENS[A-Z0-9]*\d+\.\d+\z/.freeze
    NA_VALUE = 'na'
    GENETIC_TYPE = 'genetic'
    CONTROL_VALUE = 'control'
    INTENDED_FEATURES_KEY = 'intended_features'
    TARGETING_ROLE = 'targeting'
    EXAMPLE_LIMIT = 3

    def initialize(field_values:, format:, lookup: nil)
      @field_values = field_values || {}
      @format = format.to_s
      @lookup = lookup
      @rules = Rules.perturb_extension_rules
      @parser = PerturbStructureParser.new(field_values: @field_values, format: @format)
      @structure = @parser.parse
    end

    def call
      unless PerturbAssayHelper.perturb_enabled?(@field_values, @format)
        return {
          errors: [],
          warnings: [],
          valid_checks: [{
            field: 'extension.perturb',
            status: 'skipped',
            message: 'No perturb extension detected'
          }]
        }
      end

      errors = []
      @warnings = []
      valid_checks = []

      validate_presence(errors, valid_checks)
      validate_genetic_perturbation_id(errors, valid_checks)
      validate_genetic_perturbation_strategy(errors, valid_checks)
      validate_uns_structure(errors, valid_checks)
      record_region_reference_check(valid_checks)

      status = errors.empty? ? 'passed' : 'failed'
      valid_checks << {
        field: 'extension.perturb',
        status: status,
        message: status == 'passed' ? 'Perturb schema checks passed' : 'Perturb schema checks failed'
      }

      { errors: errors, warnings: @warnings, valid_checks: valid_checks }
    end

    private

    def validate_presence(errors, valid_checks)
      has_uns = @structure[:present]
      has_id = field_present?('genetic_perturbation_id')
      has_strategy = field_present?('genetic_perturbation_strategy')

      if has_uns && !has_id
        errors << {
          field: 'extension.perturb.obs.id',
          message: 'genetic_perturbation_id is required when uns genetic_perturbations is present'
        }
      end

      if has_id && !has_uns
        errors << {
          field: 'extension.perturb.uns',
          message: 'uns genetic_perturbations is required when genetic_perturbation_id is present'
        }
      end

      if has_id && !has_strategy
        errors << {
          field: 'extension.perturb.strategy',
          message: 'genetic_perturbation_strategy is required when genetic_perturbation_id is present'
        }
      end

      if has_strategy && !has_id
        errors << {
          field: 'extension.perturb.obs.id',
          message: 'genetic_perturbation_id is required when genetic_perturbation_strategy is present'
        }
      end

      if has_uns && @structure[:perturbation_ids].empty?
        errors << {
          field: 'extension.perturb.uns',
          message: 'uns genetic_perturbations must contain at least one perturbation entry'
        }
      end

      presence_failed = errors.any? { |entry| entry[:field].start_with?('extension.perturb.') }
      valid_checks << {
        field: 'extension.perturb.presence',
        status: presence_failed ? 'failed' : 'passed',
        message: presence_failed ? 'Perturbation presence checks failed' : 'Perturbation presence checks passed'
      }
    end

    def validate_genetic_perturbation_id(errors, valid_checks)
      return unless field_present?('genetic_perturbation_id')

      before = errors.length
      path = PerturbAssayHelper.obs_field_path(@format, 'genetic_perturbation_id')
      values = Array(@field_values[path]).map(&:to_s).reject(&:blank?)

      # Schema: each cell is "na" or one or more identifiers; "All observations MUST NOT contain
      # 'na'" means the column must not be "na" for every cell, so mixed datasets are valid.
      if values.any? && values.all? { |value| value == NA_VALUE }
        errors << {
          field: 'extension.perturb.obs.id',
          message: 'genetic_perturbation_id must not be "na" for all observations'
        }
      end

      known_ids = @structure[:perturbation_ids].to_set
      values.each do |value|
        next if value == NA_VALUE

        ids = split_ids(value)
        if ids.empty?
          errors << { field: 'extension.perturb.obs.id', message: 'genetic_perturbation_id value must not be empty' }
          next
        end
        # "na" is the whole value, never one of several identifiers.
        if ids.include?(NA_VALUE)
          errors << {
            field: 'extension.perturb.obs.id',
            message: %("na" must be the whole genetic_perturbation_id value, not combined with identifiers ("#{value}"))
          }
          ids -= [NA_VALUE]
        end

        if ids.uniq.length != ids.length
          errors << {
            field: 'extension.perturb.obs.id',
            message: "genetic_perturbation_id contains duplicate identifiers: #{value}"
          }
        end

        if ids != ids.sort
          errors << {
            field: 'extension.perturb.obs.id',
            message: "genetic_perturbation_id identifiers must be in ascending lexical order: #{value}"
          }
        end

        ids.each do |id|
          next if known_ids.include?(id)

          errors << {
            field: 'extension.perturb.obs.id',
            message: "genetic_perturbation_id references unknown perturbation identifier #{id}"
          }
        end
      end

      validate_control_role_consistency(errors, values)
      validate_genetic_perturbation_type(errors, values)

      id_issues = errors.length - before
      valid_checks << {
        field: 'extension.perturb.obs.id',
        status: id_issues.positive? ? 'failed' : 'passed',
        message: id_issues.positive? ? 'genetic_perturbation_id value checks failed' : 'genetic_perturbation_id value checks passed'
      }
    end

    def validate_control_role_consistency(errors, id_values)
      strategy_values = Array(@field_values[PerturbAssayHelper.obs_field_path(@format, 'genetic_perturbation_strategy')])
                        .map(&:to_s)
                        .reject(&:blank?)
      return unless strategy_values.include?('control')

      rows = perturbation_rows('genetic_perturbation_strategy')
      if rows
        # Per cell: every identifier of a cell whose strategy is "control" must have role "control".
        offending = rows.select { |row| row['genetic_perturbation_strategy'] == 'control' }
                        .flat_map { |row| split_ids(row['genetic_perturbation_id']).reject { |id| id == NA_VALUE } }
                        .uniq
                        .reject { |id| entry_scalar(id, 'role').first.to_s == 'control' }
        offending.first(EXAMPLE_LIMIT).each do |id|
          errors << {
            field: 'extension.perturb.obs.id',
            message: "genetic_perturbations[#{id}]/role must be control: cells with genetic_perturbation_strategy \"control\" reference it"
          }
        end
        append_more(errors, 'extension.perturb.obs.id', offending.size, 'identifier')
        return
      end

      # Older extracts (no per-cell pairing): check what holds regardless of pairing, i.e. some
      # referenced identifier must have role "control".
      referenced_ids = id_values.reject { |value| value == NA_VALUE }.flat_map { |value| split_ids(value) }.uniq
      return if referenced_ids.empty?
      return if referenced_ids.any? { |id| entry_scalar(id, 'role').first.to_s == 'control' }

      errors << {
        field: 'extension.perturb.obs.id',
        message: 'genetic_perturbation_strategy is "control" for some observations, but no referenced genetic_perturbations entry has role "control"'
      }
    end

    def validate_genetic_perturbation_strategy(errors, valid_checks)
      return unless field_present?('genetic_perturbation_strategy')

      path = PerturbAssayHelper.obs_field_path(@format, 'genetic_perturbation_strategy')
      id_path = PerturbAssayHelper.obs_field_path(@format, 'genetic_perturbation_id')
      strategy_values = Array(@field_values[path]).map(&:to_s).reject(&:blank?)
      id_values = Array(@field_values[id_path]).map(&:to_s).reject(&:blank?)
      strategy_issues = 0

      allowed = @rules[:strategy_values] + [@rules[:strategy_no_perturbations]]

      strategy_values.each do |strategy|
        unless allowed.include?(strategy)
          errors << {
            field: 'extension.perturb.strategy',
            message: "Invalid genetic_perturbation_strategy value: #{strategy}"
          }
          strategy_issues += 1
        end
      end

      no_perturbations = @rules[:strategy_no_perturbations]
      rows = perturbation_rows('genetic_perturbation_strategy')
      strategy_issues += all_control_strategy_issues(errors, rows, id_values, strategy_values)
      if rows
        strategy_issues += per_cell_no_perturbation_issues(errors, rows, no_perturbations)
        valid_checks << strategy_check(strategy_issues)
        return
      end

      # Older extracts (no per-cell pairing): "na" id <=> "no perturbations" strategy, checked as
      # each side appearing exactly when the other does.
      has_na_id = id_values.include?(NA_VALUE)
      has_no_perturbations = strategy_values.include?(no_perturbations)
      if has_na_id && !has_no_perturbations
        errors << {
          field: 'extension.perturb.strategy',
          message: "genetic_perturbation_strategy must be \"#{no_perturbations}\" for observations whose genetic_perturbation_id is \"na\""
        }
        strategy_issues += 1
      elsif has_no_perturbations && id_values.any? && !has_na_id
        errors << {
          field: 'extension.perturb.strategy',
          message: "genetic_perturbation_strategy may be \"#{no_perturbations}\" only for observations whose genetic_perturbation_id is \"na\""
        }
        strategy_issues += 1
      end

      valid_checks << strategy_check(strategy_issues)
    end

    # schema_perturb.md genetic_perturbation_strategy: "If every perturbation referenced in the corresponding
    # value of obs['genetic_perturbation_id'] has the role "control" ..., then the value MUST be "control"."
    # Per cell from the extract tuples; without them, a dataset-level consequence: an id value whose
    # perturbations are all controls requires some observation with strategy "control". Returns the number
    # of errors added.
    def all_control_strategy_issues(errors, rows, id_values, strategy_values)
      if rows
        offending = rows.select do |row|
          all_control_perturbations?(row['genetic_perturbation_id']) && row['genetic_perturbation_strategy'] != CONTROL_VALUE
        end
        return 0 if offending.empty?

        found = offending.map { |row| "#{row['genetic_perturbation_id']} (#{row['genetic_perturbation_strategy'].inspect})" }
                         .uniq.first(EXAMPLE_LIMIT).join(', ')
        errors << {
          field: 'extension.perturb.strategy',
          message: "genetic_perturbation_strategy must be \"#{CONTROL_VALUE}\" for observations whose perturbations all have " \
                   "role \"#{CONTROL_VALUE}\" (found: #{found})"
        }
        return 1
      end

      all_control_ids = id_values.uniq.select { |value| all_control_perturbations?(value) }
      return 0 if all_control_ids.empty? || strategy_values.include?(CONTROL_VALUE)

      errors << {
        field: 'extension.perturb.strategy',
        message: "genetic_perturbation_strategy must be \"#{CONTROL_VALUE}\" for observations whose perturbations all have " \
                 "role \"#{CONTROL_VALUE}\", but no observation has it (control-only ids: #{all_control_ids.first(EXAMPLE_LIMIT).join(', ')})"
      }
      1
    end

    def all_control_perturbations?(value)
      return false if value.blank? || value == NA_VALUE

      ids = split_ids(value)
      ids.any? && ids.all? { |id| entry_scalar(id, 'role').first.to_s == CONTROL_VALUE }
    end

    def strategy_check(issue_count)
      {
        field: 'extension.perturb.strategy',
        status: issue_count.positive? ? 'failed' : 'passed',
        message: issue_count.positive? ? 'genetic_perturbation_strategy value checks failed' : 'genetic_perturbation_strategy value checks passed'
      }
    end

    # Per cell: genetic_perturbation_id "na" <=> strategy "no perturbations". Returns the number
    # of errors added.
    def per_cell_no_perturbation_issues(errors, rows, no_perturbations)
      before = errors.length
      na_mismatch = rows.select { |row| row['genetic_perturbation_id'] == NA_VALUE && row['genetic_perturbation_strategy'] != no_perturbations }
      if na_mismatch.any?
        found = na_mismatch.map { |row| row['genetic_perturbation_strategy'].inspect }.uniq.first(EXAMPLE_LIMIT).join(', ')
        errors << {
          field: 'extension.perturb.strategy',
          message: "genetic_perturbation_strategy must be \"#{no_perturbations}\" for observations whose genetic_perturbation_id is \"na\" (found: #{found})"
        }
      end

      perturbed_mismatch = rows.select do |row|
        row['genetic_perturbation_id'].present? && row['genetic_perturbation_id'] != NA_VALUE &&
          row['genetic_perturbation_strategy'] == no_perturbations
      end
      if perturbed_mismatch.any?
        found = perturbed_mismatch.map { |row| row['genetic_perturbation_id'] }.uniq.first(EXAMPLE_LIMIT).join(', ')
        errors << {
          field: 'extension.perturb.strategy',
          message: "genetic_perturbation_strategy may be \"#{no_perturbations}\" only for observations whose genetic_perturbation_id is \"na\" (found ids: #{found})"
        }
      end
      errors.length - before
    end

    # schema.md perturbation_types: cells with a genetic perturbation (genetic_perturbation_id not
    # "na") MUST include "genetic".
    def validate_genetic_perturbation_type(errors, id_values)
      types_path = PerturbAssayHelper.obs_field_path(@format, 'perturbation_types')
      return unless @field_values.key?(types_path) || @field_values.key?(types_path.to_sym)

      rows = perturbation_rows('perturbation_types')
      missing = if rows
                  rows.select { |row| row['genetic_perturbation_id'].present? && row['genetic_perturbation_id'] != NA_VALUE }
                      .map { |row| row['perturbation_types'].to_s }
                      .reject { |types| split_ids(types).include?(GENETIC_TYPE) }
                      .uniq
                else
                  # Older extracts: fail only when no perturbation_types value includes "genetic".
                  types = Array(@field_values[types_path]).map(&:to_s).reject(&:blank?)
                  perturbed = id_values.any? { |value| value != NA_VALUE }
                  perturbed && types.none? { |value| split_ids(value).include?(GENETIC_TYPE) } ? types.uniq : []
                end
      return if missing.empty?

      errors << {
        field: 'extension.perturb.obs.id',
        message: "perturbation_types must include \"#{GENETIC_TYPE}\" for observations with a genetic_perturbation_id " \
                 "(found: #{missing.first(EXAMPLE_LIMIT).map(&:inspect).join(', ')})"
      }
    end

    # Per-cell (genetic_perturbation_id, other column) tuples, or nil without combinations.
    def perturbation_rows(other_field)
      ObsCombinations.rows_with(@field_values, 'genetic_perturbation', 'genetic_perturbation_id', other_field)
    end

    def append_more(errors, field, total, noun)
      extra = total - EXAMPLE_LIMIT
      return unless extra.positive?

      errors << { field: field, message: "#{extra} more #{noun}#{'s' if extra > 1} with the same issue" }
    end

    def validate_uns_structure(errors, valid_checks)
      return unless @structure[:present]

      before = errors.length
      allowed_entry_keys = (@rules[:curator_required_keys] + @rules[:optional_keys]).to_set

      @structure[:perturbation_ids].each do |id|
        unless valid_perturbation_id?(id)
          errors << {
            field: 'extension.perturb.uns',
            message: "Invalid genetic perturbation identifier key: #{id}"
          }
        end

        entry = @structure[:entries][id]
        present_keys = entry[:scalar_keys].to_set
        @rules[:curator_required_keys].each do |key|
          next if present_keys.include?(key) || entry[:scalar_values][key].present?

          errors << {
            field: 'extension.perturb.uns',
            message: "genetic_perturbations[#{id}] missing required key #{key}"
          }
        end

        unexpected = present_keys - allowed_entry_keys
        unexpected.each do |key|
          errors << {
            field: 'extension.perturb.uns',
            message: "genetic_perturbations[#{id}] contains unexpected key #{key}"
          }
        end

        validate_entry_values(errors, id, entry)
      end
      warnings_before = @warnings.length
      validate_intended_features(errors)

      structure_issues = errors.length - before
      recommendations = @warnings.length - warnings_before
      status, message = if structure_issues.positive?
                          ['failed', 'genetic_perturbations structure checks failed']
                        elsif recommendations.positive?
                          ['warning', 'genetic_perturbations structure checks passed, with recommendations not met or not verified']
                        else
                          ['passed', 'genetic_perturbations structure checks passed']
                        end
      valid_checks << { field: 'extension.perturb.uns', status: status, message: message }
    end

    def validate_entry_values(errors, id, entry)
      role = entry_scalar(id, 'role').first.to_s
      if role.present? && !@rules[:role_values].include?(role)
        errors << {
          field: 'extension.perturb.uns',
          message: "genetic_perturbations[#{id}]/role must be control or targeting (found #{role})"
        }
      end

      sequence = entry_scalar(id, 'protospacer_sequence').first.to_s
      if sequence.present?
        unless sequence.match?(PROTOSPACER_SEQUENCE) && sequence.length.between?(14, 22)
          errors << {
            field: 'extension.perturb.uns',
            message: "genetic_perturbations[#{id}]/protospacer_sequence must be 14-22 ACGT characters"
          }
        end
      end

      pam = entry_scalar(id, 'protospacer_adjacent_motif').first.to_s
      if pam.present?
        unless pam.match?(PAM_VALUE)
          errors << {
            field: 'extension.perturb.uns',
            message: "genetic_perturbations[#{id}]/protospacer_adjacent_motif must be formatted as \"3' MOTIF\""
          }
        end
      end

      validate_derived_genomic_regions(errors, id, entry)
      validate_derived_features(errors, id, entry)
    end

    def validate_derived_genomic_regions(errors, id, entry)
      # Extracts made before array values were kept only hold the array marker: the regions are
      # present but their values are unknown, so the format cannot be checked.
      regions = entry_scalar(id, 'derived_genomic_regions').reject { |region| region == FieldValuesFromExtract::ARRAY_MARKER }
      return if regions.empty?

      regions.each do |region|
        match = region.match(DERIVED_REGION)
        unless match
          errors << {
            field: 'extension.perturb.uns',
            message: "genetic_perturbations[#{id}]/derived_genomic_regions contains invalid region format: #{region} " \
                     '(expected SEQUENCE_ID:START-END(STRAND), START and END without leading zeros, START >= 1)'
          }
          next
        end
        unless match[3].to_i > match[2].to_i
          errors << {
            field: 'extension.perturb.uns',
            message: "genetic_perturbations[#{id}]/derived_genomic_regions: END must be greater than START in #{region}"
          }
          next
        end
        region_reference_issue(errors, id, region, match[1], match[3].to_i)
      end

      duplicates = regions.tally.select { |_region, count| count > 1 }.keys
      return if duplicates.empty?

      errors << {
        field: 'extension.perturb.uns',
        message: "genetic_perturbations[#{id}]/derived_genomic_regions must hold unique regions (repeated: #{duplicates.first(EXAMPLE_LIMIT).join(', ')})"
      }
    end

    # schema_perturb.md: SEQUENCE_ID "MUST be a sequence identifier from the reference genome FASTA" (the Ensembl
    # dna.primary_assembly FASTA, or dna.toplevel when there is none), END within that sequence (1-based, closed).
    def region_reference_issue(errors, id, region, sequence_id, stop)
      @regions_checked = @regions_checked.to_i + 1
      lengths = region_sequences&.lengths
      return unless lengths

      # An Ensembl name that starts with "chr" may be written without it ("as in the atac schema", whose names follow
      # the core feature_chromosome rule: "The only change allowed is the removal of a "chr" prefix")
      length = lengths[sequence_id] || (lengths["chr#{sequence_id}"] unless sequence_id.start_with?('chr'))
      message = if length.nil?
                  "#{sequence_id} is not a sequence name of #{region_sequences.fasta}"
                elsif stop > length
                  "END exceeds the length of #{sequence_id} (#{length})"
                end
      return unless message

      errors << { field: 'extension.perturb.uns', message: "genetic_perturbations[#{id}]/derived_genomic_regions: #{message} in #{region}" }
    end

    # The sequence list of the declared organism, ensembl_release and ensembl_assembly, or nil when ASAP lacks it.
    def region_sequences
      return @region_sequences if defined?(@region_sequences)

      @region_sequences = (@lookup || EnsemblReferenceLookup.new).genome_sequences_at_release(
        organism_term: uns_value(Rules.field_path(@format, :uns, 'organism_ontology_term_id')),
        release: uns_value(Rules.field_path(@format, :uns, 'ensembl_release')),
        assembly: uns_value(Rules.field_path(@format, :uns, 'ensembl_assembly'))
      )
    end

    # One check for the regions' SEQUENCE_ID and END against the reference: passed, or a warning when ASAP lacks
    # the sequence list (decision 8: "not verified", not a silent pass). Absent when no region was checked.
    def record_region_reference_check(valid_checks)
      return unless @regions_checked.to_i.positive?

      if region_sequences
        valid_checks << { field: REGIONS_CHECK, status: 'passed',
                          message: "SEQUENCE_ID and END of #{@regions_checked} derived_genomic_regions checked against " \
                                   "the sequences of #{region_sequences.fasta}" }
      else
        message = 'derived_genomic_regions SEQUENCE_ID and END not verified: ' +
                  EnsemblReferenceLookup.sequence_list_missing_message(
                    uns_value(Rules.field_path(@format, :uns, 'organism_ontology_term_id')),
                    uns_value(Rules.field_path(@format, :uns, 'ensembl_release')),
                    uns_value(Rules.field_path(@format, :uns, 'ensembl_assembly'))
                  )
        valid_checks << { field: REGIONS_CHECK, status: 'warning', message: message }
      end
    end

    def uns_value(path)
      Array(@field_values[path]).first.to_s.strip.presence
    end

    def validate_derived_features(errors, id, entry)
      has_regions = entry_scalar(id, 'derived_genomic_regions').any?
      feature_ids = entry[:derived_feature_ids]
      return if feature_ids.empty?

      unless has_regions
        errors << {
          field: 'extension.perturb.uns',
          message: "genetic_perturbations[#{id}]/derived_features must not be present without derived_genomic_regions"
        }
      end

      feature_ids.each do |feature_id|
        next if feature_id.present?

        errors << {
          field: 'extension.perturb.uns',
          message: "genetic_perturbations[#{id}]/derived_features contains blank feature_id key"
        }
      end
    end

    # schema_perturb.md intended_features: an OPTIONAL dict feature_id => gene name, where feature_id is
    # the gene_id of the declared Ensembl annotation (version removed for "ENS" identifiers) and the value is
    # its gene_name, or the feature_id when the gene has none. "It is RECOMMENDED when role is "targeting"":
    # a warning when a targeting perturbation has none. The annotation lookup needs ASAP reference genes for
    # the organism and an integer ensembl_release; when ASAP lacks them the features are reported as not
    # verified (a warning).
    def validate_intended_features(errors)
      features = []
      missing = []
      @structure[:perturbation_ids].each do |id|
        entry = @structure[:entries][id]
        if entry[:scalar_keys].include?(INTENDED_FEATURES_KEY)
          errors << {
            field: 'extension.perturb.uns',
            message: "genetic_perturbations[#{id}]/#{INTENDED_FEATURES_KEY} must be a dict of feature_id => gene name"
          }
        end

        Array(entry[:intended_feature_ids]).each do |feature_id|
          value = Array(entry.dig(:intended_feature_values, feature_id)).first.to_s.strip
          label = "genetic_perturbations[#{id}]/#{INTENDED_FEATURES_KEY}[#{feature_id}]"
          if feature_id.match?(VERSIONED_ENSEMBL_ID)
            errors << { field: 'extension.perturb.uns', message: "#{label}: the version must be removed from Ensembl gene_id #{feature_id}" }
          elsif value.blank?
            errors << { field: 'extension.perturb.uns', message: "#{label} must be the gene_name of #{feature_id}, or #{feature_id} itself" }
          else
            features << [label, feature_id, value]
          end
        end

        no_features = Array(entry[:intended_feature_ids]).empty? && !entry[:scalar_keys].include?(INTENDED_FEATURES_KEY)
        missing << id if no_features && entry_scalar(id, 'role').first.to_s == TARGETING_ROLE
      end

      warn_missing_intended_features(missing)
      validate_intended_features_against_annotation(errors, features) if features.any?
    end

    # The dict is RECOMMENDED for targeting perturbations, in particular when derived_features could not
    # be computed (an empty dict cannot be told apart from an absent one in the extract).
    def warn_missing_intended_features(ids)
      return if ids.empty?

      more = ids.size > EXAMPLE_LIMIT ? " and #{ids.size - EXAMPLE_LIMIT} more" : ''
      add_warning(
        "genetic_perturbations[id]/#{INTENDED_FEATURES_KEY} is RECOMMENDED when role is \"#{TARGETING_ROLE}\": " \
        "missing for #{ids.first(EXAMPLE_LIMIT).join(', ')}#{more}"
      )
    end

    def add_warning(message)
      @warnings << { field: 'extension.perturb.uns', message: message }
    end

    def warn_features_not_verified(features, reason)
      add_warning("#{features.size} #{INTENDED_FEATURES_KEY} #{features.size == 1 ? 'entry' : 'entries'} not verified " \
                  "against the declared annotation: #{reason}")
    end

    # A missing or malformed organism or ensembl_release is reported by the core uns checks; a genebuild date
    # ("YYYY_MM", new Ensembl platform), an organism without ASAP reference genes or an unavailable gene
    # database leave the features not verified. Gene names are compared with the release annotation when ASAP
    # holds its gene tables, otherwise with ASAP's current gene names (then reported as not verified).
    def validate_intended_features_against_annotation(errors, features)
      organism = Array(@field_values[PerturbAssayHelper.organism_key(@format)]).first.to_s.strip
      tax_id = organism[/\ANCBITaxon:(\d+)\z/, 1]
      release_raw = Array(@field_values[Rules.field_path(@format, :uns, 'ensembl_release')]).first.to_s.strip
      return if tax_id.nil?

      if UnsEnsemblValidator.genebuild_date?(release_raw)
        return warn_features_not_verified(features, "ensembl_release #{release_raw.inspect} is a genebuild date (new Ensembl platform); ASAP has no gene tables for it")
      end
      return if !release_raw.match?(/\A\d+\z/) || release_raw.to_i <= 0

      release = release_raw.to_i
      lookup = @lookup || EnsemblReferenceLookup.new
      remote_organism = lookup.remote_organism_for_tax_id(tax_id.to_i)
      return warn_features_not_verified(features, "ASAP has no reference genes for #{organism}") unless remote_organism

      gene_ids = features.map { |_label, feature_id, _value| feature_id }.uniq
      statuses = lookup.gene_statuses_at_release(organism_id: remote_organism.id, release: release, ensembl_ids: gene_ids)
      return warn_features_not_verified(features, 'ASAP reference gene database unavailable') if statuses.values.include?(:unavailable)

      lookup.preload_release_gene_names(feature_reference: organism, release: release, ensembl_ids: gene_ids)
      issues = []
      names_unverified = 0
      features.each do |label, feature_id, value|
        case statuses[lookup.normalize_ensembl_id(feature_id)] || :not_found
        when :not_found
          issues << "#{label}: #{feature_id} is not a gene of #{organism} in ASAP reference genes"
        when :too_new, :deprecated
          issues << "#{label}: #{feature_id} is not in Ensembl release #{release}"
        else
          names_unverified += 1 unless release_annotation?(lookup, organism, feature_id, release)
          expected = lookup.expected_feature_name(feature_reference: organism, index_id: feature_id, biotype: 'gene', release: release)
          next if expected.blank? || value == expected

          issues << "#{label} must be the gene_name #{expected.inspect} (found #{value.inspect})"
        end
      end

      issues.first(EXAMPLE_LIMIT).each { |message| errors << { field: 'extension.perturb.uns', message: message } }
      append_more(errors, 'extension.perturb.uns', issues.size, 'intended feature')
      return unless names_unverified.positive?

      add_warning("#{names_unverified} #{INTENDED_FEATURES_KEY} gene #{names_unverified == 1 ? 'name' : 'names'} compared with " \
                  "ASAP's current gene names, not verified against Ensembl release #{release} (gene tables of the " \
                  'release not available in ASAP)')
    end

    # True when ASAP holds the gene in the annotation of the release (its gene tables are loaded).
    # The expected name comes from the release (its gene tables were read for this ID, or it has an annotation),
    # not from ASAP's current gene names.
    def release_annotation?(lookup, organism, feature_id, release)
      if lookup.respond_to?(:release_tables_read?) &&
         lookup.release_tables_read?(feature_reference: organism, ensembl_id: lookup.normalize_ensembl_id(feature_id),
                                     release: release)
        return true
      end

      lookup.gene_annotation_at_release(feature_reference: organism, ensembl_id: feature_id, release: release).present?
    end

    def valid_perturbation_id?(id)
      return false if id.blank? || id == 'na'
      return false if id.match?(ID_FORBIDDEN_CHARS)

      id.ascii_only?
    end

    def entry_scalar(id, key)
      entry = @structure[:entries][id]
      return [] unless entry

      values = entry[:scalar_values][key]
      return values if values.present?

      path = "#{PerturbAssayHelper.uns_root_prefix(@format)}#{id}/#{key}"
      Array(@field_values[path]).map(&:to_s).reject(&:blank?)
    end

    def split_ids(value)
      value.to_s.split(@rules[:id_delimiter]).map(&:strip).reject(&:blank?)
    end

    def field_present?(field_name)
      PerturbAssayHelper.present_values?(@field_values[PerturbAssayHelper.obs_field_path(@format, field_name)])
    end
  end
end
