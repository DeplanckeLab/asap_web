# frozen_string_literal: true

require 'test_helper'
require 'tmpdir'

# FindMarkers evidence rows: the marker TSV's stable_id column (loom /row_attrs/_StableID) reaches the client,
# so R copies (Flg, Flg.1), which share ensembl_id and gene_name, keep their own row; "__unknown" is no gene id.
class MarkerRowsStableIdTest < ActiveSupport::TestCase
  def parse(tsv)
    Dir.mktmpdir('asap_marker_rows') do |dir|
      path = Pathname.new(dir) + 'cat_1.tsv'
      File.write(path, tsv)
      controller = ProjectsController.new
      controller.define_singleton_method(:marker_category_tsv_path) { |*_args, **_kw| path }
      controller.send(:parse_marker_rows_for_category, nil, 0)
    end
  end

  test 'de.v8.py cat_N.tsv with stable_id' do
    tsv = <<~TSV
      ensembl_id\tgene_name\tstable_id\tlog Fold-Change\tp-value\tFDR\tAvg. Exp. Group 1\tAvg. Exp. Group 2\tTau\tSpecificity
      ENSMUSG49999\tFlg\t100553\t2.7\t1e-08\t1e-06\t30.5\t4.2\t0.8\t5.0
      ENSMUSG49999\tFlg\t101043\t2.1\t1e-06\t1e-04\t10.5\t2.2\t0.7\t3.0
      __unknown\tunkA\t101358\t-1.8\t1e-05\t1e-03\t0.5\t4.2\t0.6\t0.2
    TSV
    res = parse(tsv)
    up = res[:rows_up]
    assert_equal %w[100553 101043], up.map { |r| r[:stable_id] }
    assert_equal %w[ENSMUSG49999 ENSMUSG49999], up.map { |r| r[:gene_id] }
    down = res[:rows_down].first
    assert_equal '101358', down[:stable_id]
    assert_equal 'unkA', down[:gene_id]
    assert_equal 'unkA', down[:gene]
  end

  test 'old tables without stable_id keep their rows without a stable id' do
    tsv = <<~TSV
      ensembl_id\tgene_name\tlog Fold-Change\tp-value\tFDR\tAvg. Exp. Group 1\tAvg. Exp. Group 2
      ENSMUSG49999\tFlg\t2.7\t1e-08\t1e-06\t30.5\t4.2
      __unknown\tunkA\t1.8\t1e-05\t1e-03\t5.5\t0.2
    TSV
    up = parse(tsv)[:rows_up]
    assert_equal 2, up.size
    assert(up.none? { |r| r.key?(:stable_id) })
    assert_equal %w[ENSMUSG49999 unkA], up.map { |r| r[:gene_id] }
  end

  test 'Java FindMarkers table: stable_id column first' do
    tsv = <<~TSV
      stable_id\toriginal_gene\tgene\tensembl\tlogfc\tpval\tfdr\tavg_1\tavg_not_1
      42\tFlg.1\tFlg\tENSMUSG49999\t2.5\t1e-08\t1e-06\t3.0\t0.5
    TSV
    row = parse(tsv)[:rows_up].first
    assert_equal '42', row[:stable_id]
    assert_equal 'ENSMUSG49999', row[:gene_id]
  end
end
