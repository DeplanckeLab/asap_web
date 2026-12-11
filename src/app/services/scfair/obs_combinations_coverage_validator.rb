# frozen_string_literal: true

module Scfair
  # A per-cell combination group (obs.combinations) with more distinct tuples than the extract keeps
  # is truncated: the rules that read it saw only the most frequent tuples. Each check category
  # listed for the group in rules.yaml obs_combination_groups then gets a "not fully verified"
  # warning, so a truncated group never passes silently.
  class ObsCombinationsCoverageValidator
    CHECK_ID = 'obs.combinations'
    # MAX_COMBINATION_ROWS in lib/scfair/scfair_loom_h5ad_extract_parser.py.
    KEPT_ROWS = 100_000

    def initialize(field_values:, format: 'h5ad')
      @field_values = field_values || {}
      @format = format.to_s
    end

    def call
      warnings = []
      Rules.obs_combination_groups.each do |group, categories|
        next unless ObsCombinations.truncated?(@field_values, group)

        message = truncation_message(ObsCombinations.block_for(@field_values, group))
        categories.each do |category|
          warnings << { field: "obs.combinations.#{group}", message: message, check_id: category }
        end
      end
      { errors: [], warnings: warnings, valid_checks: [] }
    end

    private

    def truncation_message(block)
      columns = Array(block['columns'] || block[:columns]).map(&:to_s).join(', ')
      kept = Array(block['rows'] || block[:rows]).size
      kept = KEPT_ROWS if kept.zero?
      total = block['n_rows_total'] || block[:n_rows_total]
      cells = block['n_cells_not_listed'] || block[:n_cells_not_listed]
      kept_text = ActiveSupport::NumberHelper.number_to_delimited(kept)
      if total.nil? || cells.nil?
        return Rules.check_message(CHECK_ID, 'truncated_uncounted', format: @format, columns: columns, kept: kept_text)
      end

      Rules.check_message(
        CHECK_ID, 'truncated',
        format: @format,
        columns: columns,
        kept: kept_text,
        total: ActiveSupport::NumberHelper.number_to_delimited(total.to_i),
        cells: ActiveSupport::NumberHelper.number_to_delimited(cells.to_i)
      )
    end
  end
end
