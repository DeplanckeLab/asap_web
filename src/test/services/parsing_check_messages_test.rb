# frozen_string_literal: true

require 'test_helper'

# parse.v8.py (asap_run >= v8.11) writes the parsing-page checks and "parsing_checks": 1 into output.json; the
# page computes them only for older output.json files, with the same messages as before.
class ParsingCheckMessagesTest < ActiveSupport::TestCase
  def legacy(results, col_label: 'cells')
    ParsingCheckMessages.legacy(results, row_label: 'genes', col_label: col_label, organism_name: 'Homo sapiens')
  end

  test 'legacy? only for an output.json without parsing_checks' do
    assert ParsingCheckMessages.legacy?({ 'nber_rows' => 10 })
    assert_not ParsingCheckMessages.legacy?({ 'nber_rows' => 10, 'parsing_checks' => 1 })
    assert_not ParsingCheckMessages.legacy?(nil)
  end

  test 'a clean count matrix only gets the zeros note' do
    out = legacy({ 'nber_rows' => 2000, 'nber_cols' => 500, 'nber_zeros' => 900_000, 'is_count_table' => 1,
                   'nber_not_found_genes' => 0 })
    assert_equal [], out[:errors]
    assert_equal ['90.0% of values are zeros'], out[:infos]
  end

  test 'old messages for a small float matrix with many genes not found, bulk label' do
    out = legacy({ 'nber_rows' => 2, 'nber_cols' => 2, 'nber_zeros' => 0, 'is_count_table' => 0,
                   'nber_not_found_genes' => 1 }, col_label: 'samples')
    assert_equal 4, out[:errors].size
    assert_includes out[:errors], 'For many steps of the pipeline at least three genes are required'
    assert_includes out[:errors],
                    'Original dataset has less than 3 samples. For many steps of the pipeline at least three samples are required'
    assert_includes out[:errors],
                    'The original matrix contains floats. Many methods will NOT be available if your original file is not a count matrix'
    assert_includes out[:errors],
                    '1 (50.0%) genes were not found in Ensembl. Did you select the right species (now Homo sapiens)? if not, reset the project'
  end

  test 'few genes not found is a note, no column is the delimiter error' do
    out = legacy({ 'nber_rows' => 1000, 'nber_cols' => 10, 'nber_not_found_genes' => 20 })
    assert_includes out[:infos], '20 (2.0%) genes were not found in Ensembl'
    out = legacy({ 'nber_rows' => 1000, 'nber_cols' => 0 })
    assert_equal ['You may have selected wrong parameters for the parsing, in particular not the appropriated delimiter'],
                 out[:errors]
  end
end
