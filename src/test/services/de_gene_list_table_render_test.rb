# frozen_string_literal: true

require 'test_helper'

# DE gene list rows carry the loom stable id (Gene index -> _StableID) for "Add selected to gene panel",
# mark rows without a single loom row, and never link "__unknown" to Ensembl.
class DeGeneListTableRenderTest < ActiveSupport::TestCase
  def render_table(data, stable_ids)
    fields = Basic.de_gene_list_fields_for_n_cols(10)
    ApplicationController.render(
      partial: 'runs/de_gene_list_table',
      locals: { compact: true },
      assigns: { fields: fields, data: data, de_loom_stable_ids: stable_ids, ensembl_genome_browser_assembly: 'GRCm39', project: nil }
    )
  end

  test 'rows get data-stable-id; unresolved and __unknown rows are handled' do
    data = [
      ['4', 'ENSMUSG00000049999', 'Flg', '', '', '1.5', '0.001', '0.01', '2', '1'],
      ['2', 'ENSMUSG00000049999', 'Flg', '', '', '1.4', '0.001', '0.01', '2', '1'],
      ['3', '__unknown', 'unkA', '', '', '1.3', '0.001', '0.01', '2', '1'],
      ['', 'ENSMUSG00000074637', 'Sox2', '', '', '1.2', '0.001', '0.01', '2', '1']
    ]
    html = render_table(data, %w[1009 1008 1007 1006 1005])
    checkboxes = html.scan(/<input type="checkbox"\s+class="de-viz-gene-checkbox"[^>]*>/m)
    assert_equal 4, checkboxes.size
    assert_match(/data-stable-id="1005"/, checkboxes[0])
    assert_match(/data-stable-id="1007"/, checkboxes[1])
    assert_match(/data-stable-id="1006"/, checkboxes[2])
    assert_match(/data-ensembl-id=""/, checkboxes[2])
    refute_match(/data-stable-id/, checkboxes[3])
    assert_match(/data-loom-row-unresolved="1"/, checkboxes[3])
    refute_match(/__unknown/, html)
    assert_equal 3, html.scan(%r{genome-browser/GRCm39\?focus=gene:ENSMUSG}).size
  end
end
