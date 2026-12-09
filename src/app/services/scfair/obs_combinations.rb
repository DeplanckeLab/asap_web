# frozen_string_literal: true

module Scfair
  # Per-cell obs value tuples from the minimal extract ("obs.combinations", built by
  # OBS_COMBINATIONS in lib/scfair/scfair_loom_h5ad_extract_parser.py). Cross-field rules use
  # them to know which values occur on the same cell; per-column distinct values cannot.
  #
  # Older extracts (and stored reports) have no combinations: callers must fall back to their
  # per-column behaviour when rows returns nil.
  module ObsCombinations
    KEY = 'obs#combinations'
    N_CELLS = 'n_cells'

    module_function

    # Rows of one combination group as hashes { column => value or nil, 'n_cells' => count },
    # or nil when the group is not available.
    def rows(field_values, name)
      block = block_for(field_values, name)
      return nil unless block

      columns = Array(block['columns'] || block[:columns]).map(&:to_s)
      Array(block['rows'] || block[:rows]).map do |row|
        values = Array(row)
        entry = columns.each_with_index.to_h { |column, index| [column, presence(values[index])] }
        entry[N_CELLS] = values[columns.size].to_i
        entry
      end
    end

    # Rows restricted to groups carrying every listed column.
    def rows_with(field_values, name, *required_columns)
      return nil unless columns(field_values, name).then { |cols| required_columns.all? { |col| cols.include?(col.to_s) } }

      rows(field_values, name)
    end

    def columns(field_values, name)
      block = block_for(field_values, name)
      block ? Array(block['columns'] || block[:columns]).map(&:to_s) : []
    end

    def truncated?(field_values, name)
      block = block_for(field_values, name)
      block.present? && (block['truncated'] || block[:truncated]) == true
    end

    def block_for(field_values, name)
      root = field_values[KEY] || field_values[KEY.to_sym]
      return nil unless root.is_a?(Hash)

      block = root[name.to_s] || root[name.to_sym]
      block.is_a?(Hash) ? block : nil
    end

    def presence(value)
      text = value.to_s.strip
      text.empty? ? nil : text
    end
  end
end
