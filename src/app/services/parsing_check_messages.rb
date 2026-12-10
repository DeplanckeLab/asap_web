# frozen_string_literal: true

# Parsing-page checks for a parse output.json written before parse.v8.py wrote them itself.
#
# Since asap_run v8.11, parse.v8.py puts these checks in output.json ("errors" for the danger box, "messages" for
# notes) and sets "parsing_checks": 1; the parsing page then shows them as they are. Projects parsed by an older
# image (or an instance still pinned to one) have no "parsing_checks" key: their messages are computed here, as
# asap_web always did.
class ParsingCheckMessages
  def self.legacy?(results)
    results.is_a?(Hash) && results['parsing_checks'].blank?
  end

  # Returns { errors: [String], infos: [String] }.
  def self.legacy(results, row_label:, col_label:, organism_name:)
    errors = []
    infos = []
    nber_rows = results['nber_rows']
    nber_cols = results['nber_cols']

    errors << "For many steps of the pipeline at least three #{row_label} are required" if nber_rows && nber_rows < 3

    if nber_cols && nber_cols == 0
      errors << 'You may have selected wrong parameters for the parsing, in particular not the appropriated delimiter'
    elsif nber_cols && nber_cols < 3
      errors << "Original dataset has less than 3 #{col_label}. For many steps of the pipeline at least three #{col_label} are required"
    end

    if results.key?('is_count_table') && results['is_count_table'] != 1 && results['is_count_table'] != true
      errors << 'The original matrix contains floats. Many methods will NOT be available if your original file is not a count matrix'
    end

    nber_not_found_genes = results['nber_not_found_genes']
    if nber_not_found_genes && nber_not_found_genes > 0
      total_genes = nber_rows || 1
      not_found_percentage = (nber_not_found_genes.to_f * 100 / total_genes).round(2)
      msg = "#{nber_not_found_genes} (#{not_found_percentage}%) #{row_label} were not found in Ensembl"
      if not_found_percentage >= 5
        errors << "#{msg}. Did you select the right species (now #{organism_name || 'Unknown'})? if not, reset the project"
      else
        infos << msg
      end
    end

    if results['nber_zeros'] && nber_rows && nber_cols
      total_values = nber_rows.to_f * nber_cols.to_f
      if total_values > 0
        zero_percentage = ((results['nber_zeros'].to_f * 100) / total_values).round(2)
        infos << "#{zero_percentage}% of values are zeros"
      end
    end

    { errors: errors, infos: infos }
  end
end
