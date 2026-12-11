# frozen_string_literal: true

module Scfair
  # schema_atac.md "scATAC-seq Asset: Fragments File": checks the content of the fragments file uploaded to a project
  # (dna_accessibility.tsv.bgz), or given to a standalone file check (ComplianceFragmentsInput), from the summary
  # FragmentsCheckRunner returns (lib/scfair/scfair_fragments_check.py
  # streams the file once in the asap_run container; Python because it also reads the dataset's obs index with h5py):
  # - extension.atac.fragments.format: bgzip-compressed (BGZF blocks, so that tabix can index it), five header-less
  #   tab-separated columns, the rows of each chromosome contiguous (chromosomes in any order) and sorted by start,
  #   start an integer >= 0 below the end, read count an integer >= 1, each row a unique fragment; the file SHOULD
  #   end with the BGZF end-of-file block (a warning);
  # - extension.atac.fragments.chromosomes: chromosome names from the sequence list of the declared organism,
  #   ensembl_release and ensembl_assembly, every end at most the sequence length (a warning "not verified" when ASAP
  #   holds no list for them);
  # - extension.atac.fragments.barcodes: every obs index value (global obs for .h5mu) in the barcode column, every
  #   barcode an obs index value.
  class FragmentsFileValidator
    FORMAT_CHECK = 'extension.atac.fragments.format'
    CHROMOSOMES_CHECK = 'extension.atac.fragments.chromosomes'
    BARCODES_CHECK = 'extension.atac.fragments.barcodes'
    EXAMPLE_LIMIT = 3
    # Rules of scfair_fragments_check.py, in report order (barcode_not_in_obs belongs to the barcode check).
    FORMAT_ISSUES = %w[header_line columns chromosome_blank start_not_int end_not_int end_not_greater count_not_int
                       count_below_one barcode_blank unsorted_chromosome unsorted_start duplicate_fragment].freeze

    def initialize(fragments_path:, dataset_path:, field_values:, format:, lookup: nil, runner: nil)
      @fragments_path = fragments_path
      @dataset_path = dataset_path
      @field_values = field_values || {}
      @format = format.to_s
      @lookup = lookup
      @runner = runner || FragmentsCheckRunner.new
    end

    def call
      @result = { errors: [], warnings: [], valid_checks: [] }
      summary = begin
        @runner.summary(fragments_path: @fragments_path, dataset_path: @dataset_path)
      rescue FragmentsCheckRunner::LimitExceeded => e
        fail_check(FORMAT_CHECK, Rules.atac_message(:fragments_limit_exceeded, reason: e.message))
        skip_check(CHROMOSOMES_CHECK, Rules.atac_message(:fragments_limit_exceeded_skip))
        skip_check(BARCODES_CHECK, Rules.atac_message(:fragments_limit_exceeded_skip))
        return @result
      rescue StandardError => e
        warn_check(FORMAT_CHECK, Rules.atac_message(:fragments_not_checked, reason: e.message))
        return @result
      end

      readable = validate_format(summary)
      if readable
        validate_chromosomes(summary)
        validate_barcodes(summary)
      else
        skip_check(CHROMOSOMES_CHECK, Rules.atac_message(:fragments_unreadable_skip))
        skip_check(BARCODES_CHECK, Rules.atac_message(:fragments_unreadable_skip))
      end
      @result
    end

    private

    # False when the file could not be read to its end (not BGZF, or a corrupt block).
    def validate_format(summary)
      bgzf = summary['bgzf'] || {}
      issues = []
      issues << Rules.atac_message(:fragments_not_bgzf, detail: bgzf['error']) unless bgzf['valid']
      found = summary['issues'] || {}
      FORMAT_ISSUES.each do |code|
        next unless found[code]

        issues << issue_text(code, found[code])
      end
      issues << Rules.atac_message(:fragments_no_rows) if bgzf['valid'] && summary['rows'].to_i.zero?

      if issues.any?
        fail_check(FORMAT_CHECK, Rules.atac_message(:fragments_format_failed, issues: issues.join('; ')))
      elsif !bgzf['eof_marker']
        warn_check(FORMAT_CHECK, Rules.atac_message(:fragments_eof_missing, rows: summary['rows']))
      else
        pass_check(FORMAT_CHECK, Rules.atac_message(:fragments_format_passed, rows: summary['rows']))
      end
      bgzf['valid'] == true
    end

    def issue_text(code, issue)
      examples = Array(issue['examples']).first(EXAMPLE_LIMIT).join('; ')
      text = "#{Rules.atac_message(:"fragments_issue_#{code}")} (#{issue['count']} rows"
      text += ", e.g. #{examples}" if examples.present?
      "#{text})"
    end

    def validate_chromosomes(summary)
      chromosomes = Array(summary['chromosomes'])
      return skip_check(CHROMOSOMES_CHECK, Rules.atac_message(:fragments_no_rows)) if chromosomes.empty?

      organism = uns_value('organism_ontology_term_id')
      release = uns_value('ensembl_release')
      assembly = uns_value('ensembl_assembly')
      sequences = organism && lookup.genome_sequences_at_release(organism_term: organism, release: release, assembly: assembly)
      unless sequences
        message = Rules.atac_message(:fragments_chromosomes_not_verified, chromosomes: chromosomes.size,
                                                                           reason: EnsemblReferenceLookup.sequence_list_missing_message(organism, release, assembly))
        return warn_check(CHROMOSOMES_CHECK, message)
      end

      lengths = sequences.lengths
      # Ensembl names that start with "chr" may be written without it (same convention as feature_chromosome)
      chr_stripped = lengths.keys.select { |name| name.start_with?('chr') }.to_h { |name| [name.delete_prefix('chr'), name] }
      unknown = []
      too_long = []
      chromosomes.each do |chromosome|
        name = chromosome['name'].to_s
        ensembl_name = lengths.key?(name) ? name : chr_stripped[name]
        if ensembl_name.nil?
          unknown << "#{name} (#{chromosome['rows']} rows)"
        elsif chromosome['max_end'].to_i > lengths[ensembl_name]
          too_long << "#{name}: end #{chromosome['max_end']} > #{lengths[ensembl_name]}"
        end
      end

      if unknown.any? || too_long.any?
        parts = []
        parts << Rules.atac_message(:fragments_chromosomes_unknown, count: unknown.size, fasta: sequences.fasta,
                                                                    examples: unknown.first(EXAMPLE_LIMIT).join(', ')) if unknown.any?
        parts << Rules.atac_message(:fragments_chromosomes_too_long, examples: too_long.first(EXAMPLE_LIMIT).join(', ')) if too_long.any?
        fail_check(CHROMOSOMES_CHECK, parts.join('; '))
      else
        pass_check(CHROMOSOMES_CHECK, Rules.atac_message(:fragments_chromosomes_passed, chromosomes: chromosomes.size,
                                                                                         fasta: sequences.fasta, release: release))
      end
    end

    def validate_barcodes(summary)
      obs = summary['obs'] || {}
      return warn_check(BARCODES_CHECK, Rules.atac_message(:fragments_barcodes_not_verified, reason: 'no dataset given')) if obs.empty?
      # The obs index is required (schema_atac.md): a dataset whose index cannot be read, or that the input guard
      # refuses, fails the check rather than leaving the barcodes unverified.
      return fail_check(BARCODES_CHECK, Rules.atac_message(:fragments_barcodes_obs_unreadable, reason: obs['error'])) if obs['error']

      parts = []
      if obs['missing_count'].to_i.positive?
        parts << Rules.atac_message(:fragments_barcodes_missing, count: obs['missing_count'], n_obs: obs['n_obs'],
                                                                 examples: Array(obs['missing_examples']).first(EXAMPLE_LIMIT).join(', '))
      end
      foreign = summary.dig('issues', 'barcode_not_in_obs')
      if foreign
        distinct = obs['distinct_barcodes_not_in_obs'].to_s
        distinct += '+' if obs['distinct_barcodes_not_in_obs_capped']
        parts << Rules.atac_message(:fragments_barcodes_not_in_obs, rows: foreign['count'], distinct: distinct,
                                                                    examples: Array(foreign['examples']).first(EXAMPLE_LIMIT).join('; '))
      end

      if parts.any?
        fail_check(BARCODES_CHECK, parts.join('; '))
      else
        pass_check(BARCODES_CHECK, Rules.atac_message(:fragments_barcodes_passed, n_obs: obs['n_obs'], source: obs['source']))
      end
    end

    def lookup
      @lookup ||= EnsemblReferenceLookup.new
    end

    def uns_value(name)
      Array(@field_values[Rules.field_path(@format, :uns, name)]).first.to_s.strip.presence
    end

    def pass_check(field, message)
      @result[:valid_checks] << { field: field, status: 'passed', message: message }
    end

    def skip_check(field, message)
      @result[:valid_checks] << { field: field, status: 'skipped', message: message }
    end

    def warn_check(field, message)
      @result[:warnings] << { field: field, message: message }
      @result[:valid_checks] << { field: field, status: 'warning', message: message }
    end

    def fail_check(field, message)
      @result[:errors] << { field: field, message: message }
      @result[:valid_checks] << { field: field, status: 'failed', message: message }
    end
  end
end
