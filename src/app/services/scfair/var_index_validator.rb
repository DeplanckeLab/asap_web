# frozen_string_literal: true

module Scfair
  # Validates var pandas.DataFrame index: presence, uniqueness, and per-feature format.
  class VarIndexValidator
    CHECK_PREFIX = 'var.index'
    SPIKE_IN_BIOTYPE = 'spike-in'
    ENSEMBL_ID_PATTERN = /\AENS[A-Z]*\d+\z/
    EXAMPLE_LIMIT = 3
    # ASAP's Accession is not unique: genes not found in Ensembl all get UNKNOWN_ID, and several rows can share an
    # Ensembl ID (e.g. R make.unique copies Flg, Flg.1). The H5AD export makes the index unique by adding -1, -2, ...
    # (AnnData var_names_make_unique), so a repeat of ENSG00000186092 is exported as ENSG00000186092-1.
    UNKNOWN_ID = '__unknown'
    MADE_UNIQUE_ENSEMBL = /\A(ENS[A-Z]*\d+)-\d+\z/

    def self.unknown_id?(id)
      value = id.to_s.strip
      value == UNKNOWN_ID || value.match?(/\A#{UNKNOWN_ID}-\d+\z/)
    end

    # The Ensembl ID a repeat renamed by the H5AD export stands for ("ENSG00000186092-1" -> "ENSG00000186092").
    def self.made_unique_base(id)
      id.to_s.strip[MADE_UNIQUE_ENSEMBL, 1]
    end

    # What the scFAIR H5AD export would reduce (Scfair::GenePolicy): Ensembl IDs repeated on several rows and genes
    # not found in Ensembl. Stored in the project report (gene_index), where the compliance page reads whether the
    # owner has a choice to make.
    def self.gene_index_summary(ids)
      counts = Array(ids).map { |id| id.to_s.strip }.reject(&:empty?).tally
      repeated = counts.reject { |id, count| count < 2 || unknown_id?(id) }
      {
        n_genes: counts.values.sum,
        n_repeated_ids: repeated.size,
        n_repeated_rows: repeated.values.sum,
        n_unknown: counts.sum { |id, count| unknown_id?(id) ? count : 0 }
      }
    end

    # gene_policy (Scfair::GenePolicy) applies to a project loom only: the scFAIR H5AD export then writes one row per
    # Ensembl ID, so repeated and unknown IDs in the loom pass with a note saying what the export does with them.
    def initialize(field_values:, format:, gene_policy: nil)
      @field_values = field_values || {}
      @format = format.to_s
      @gene_policy = @format == 'loom' && GenePolicy.valid?(gene_policy) ? gene_policy.to_s : nil
    end

    def call
      errors = []
      valid_checks = []
      resolved = VarIndexSeries.resolve(@field_values, @format)

      unless resolved
        validate_presence_missing(errors, valid_checks)
        return { errors: errors, valid_checks: valid_checks }
      end

      report_field = Rules.var_index_schema_field
      ids = resolved[:values].reject(&:blank?)
      if ids.empty?
        record_failure(errors, valid_checks, field: report_field, message: 'Var index identifiers are missing or empty')
        return { errors: errors, valid_checks: valid_checks }
      end

      record_pass(valid_checks, report_field, "Var index present (#{ids.size} feature identifiers)")
      validate_uniqueness(errors, valid_checks, ids)
      validate_format(errors, valid_checks, ids)

      { errors: errors, valid_checks: valid_checks, gene_index: self.class.gene_index_summary(ids) }
    end

    private

    def validate_presence_missing(errors, valid_checks)
      report_field = Rules.var_index_schema_field
      file_path = Rules.var_index_file_path(@format)
      manifest_key = Rules.var_index_manifest_key
      hint = if @format == 'loom'
               " (Loom file: #{file_path} or anndata_mapping #{manifest_key})"
             else
               " (H5AD file: #{file_path})"
             end
      record_failure(errors, valid_checks, field: report_field, message: "Var index identifiers are missing#{hint}")
    end

    def validate_uniqueness(errors, valid_checks, ids)
      check_id = "#{CHECK_PREFIX}.uniqueness"
      counts = ids.tally
      duplicates = counts.select { |_id, count| count > 1 }.keys
      if duplicates.any? && @gene_policy
        record_reduced_uniqueness(errors, valid_checks, check_id, counts, duplicates)
        return
      end
      if duplicates.any?
        record_failure(errors, valid_checks, field: check_id, message: uniqueness_failure_message(counts, duplicates))
        return
      end

      record_pass(valid_checks, check_id, "Var index identifiers are unique (#{ids.size} features)")
    end

    # Says what the repeats are, so the message can be acted on: Ensembl IDs carried by several rows (copies of one
    # gene) and genes not found in Ensembl, which all share UNKNOWN_ID.
    def uniqueness_failure_message(counts, duplicates)
      repeated = duplicates.reject { |id| self.class.unknown_id?(id) }
      n_unknown = counts.sum { |id, count| self.class.unknown_id?(id) ? count : 0 }
      parts = []
      if repeated.any?
        examples = repeated.first(EXAMPLE_LIMIT).map { |id| "#{id} on #{counts[id]} rows" }
        suffix = repeated.size > EXAMPLE_LIMIT ? '; ...' : ''
        parts << "#{repeated.size} Ensembl gene #{repeated.size == 1 ? 'ID is' : 'IDs are'} repeated on several rows, " \
                 "e.g. copies of one gene such as R make.unique names Flg, Flg.1 (#{examples.join('; ')}#{suffix})"
      end
      parts << "#{n_unknown} genes were not found in Ensembl and share the placeholder #{UNKNOWN_ID}" if n_unknown > 1
      action = if @format == 'loom'
                 'choose how the scFAIR H5AD export handles them ("Genes sharing an Ensembl ID", in the ' \
                   'scFAIR-compliant H5AD box of the compliance page): it then leaves the unknown genes out and ' \
                   'keeps one row per ID'
               else
                 'merge the repeated rows, and give the unknown genes an Ensembl ID or remove them'
               end
      "Var index identifiers must be unique: #{parts.join('; ')}. scFAIR needs one row per gene: #{action}"
    end

    # A loom with a gene policy: the scFAIR H5AD export leaves the unknown genes out and keeps one row per Ensembl ID.
    def record_reduced_uniqueness(errors, valid_checks, check_id, counts, duplicates)
      repeated = duplicates.reject { |id| self.class.unknown_id?(id) }
      n_unknown = counts.sum { |id, count| self.class.unknown_id?(id) ? count : 0 }
      n_known = counts.count { |id, _count| !self.class.unknown_id?(id) }
      if n_known.zero?
        record_failure(errors, valid_checks, field: check_id,
                                             message: "None of the #{counts.values.sum} genes was found in Ensembl, so " \
                                                      'the scFAIR H5AD would have no gene. Check the project species')
        return
      end

      parts = []
      if repeated.any?
        n_rows = repeated.sum { |id| counts[id] }
        parts << "#{repeated.size} Ensembl #{repeated.size == 1 ? 'ID is' : 'IDs are'} shared by #{n_rows} rows " \
                 "(#{GenePolicy.effect(@gene_policy)})"
      end
      parts << "#{n_unknown} #{n_unknown == 1 ? 'gene' : 'genes'} not found in Ensembl are left out" if n_unknown.positive?
      record_pass(valid_checks, check_id,
                  "The scFAIR H5AD export writes one row per Ensembl ID (#{n_known} genes): #{parts.join('; ')}. " \
                  "Choice: #{GenePolicy.label(@gene_policy).downcase}")
    end

    def validate_format(errors, valid_checks, ids)
      check_id = "#{CHECK_PREFIX}.format"
      rows = paired_index_rows(ids)
      issues = rows.filter_map { |row| format_issue(row) }

      if issues.any?
        message = build_failure_message(
          summary: 'Var index identifiers must follow schema format rules (ERCC spike-ins; Ensembl gene_id without version suffix)',
          failed_count: issues.size,
          total_count: rows.size,
          examples: issues
        )
        record_failure(errors, valid_checks, field: check_id, message: message)
        return
      end

      record_pass(valid_checks, check_id, "Var index format rules satisfied for #{ids.size} features")
    end

    def paired_index_rows(ids)
      biotype_path = Rules.field_path(@format, :var, 'feature_biotype')
      biotypes = VarIndexSeries.series_for_path(@field_values, biotype_path)
      if biotypes.length == ids.length
        ids.each_with_index.map do |id, index|
          { index_id: id, feature_biotype: biotypes[index].to_s.strip }
        end
      else
        ids.map { |id| { index_id: id, feature_biotype: nil } }
      end
    end

    def format_issue(row)
      id = row[:index_id].to_s.strip
      biotype = row[:feature_biotype].to_s.strip.presence

      return "#{id.presence || '(blank)'}: identifier must be non-empty" if id.blank?

      if spike_in_row?(biotype, id)
        unless Rules.ercc_spike_in_id?(id)
          return "#{id}: spike-in var index must be one of the 92 ERCC identifiers of cms_095047.txt, " \
                 'written exactly (e.g. ERCC-00002)'
        end

        return nil
      end

      if id.start_with?(Rules.var_index_ensembl_prefix)
        if (base = self.class.made_unique_base(id))
          return "#{id}: repeat of #{base} renamed by the H5AD export (several rows share this Ensembl gene ID; " \
                 'merge them into one row)'
        end
        return "#{id}: Ensembl gene_id must not include a version suffix" if id.match?(/\.\d+\z/)
        return "#{id}: invalid Ensembl stable identifier format" unless id.match?(ENSEMBL_ID_PATTERN)
      end

      nil
    end

    def spike_in_row?(biotype, id)
      biotype == SPIKE_IN_BIOTYPE || id.match?(/\AERCC-/i)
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

    def record_pass(valid_checks, field, message)
      valid_checks << { field: field, status: 'passed', message: message }
    end

    def record_failure(errors, valid_checks, field:, message:)
      errors << { field: field, message: message }
      valid_checks << { field: field, status: 'failed', message: message }
    end
  end
end
