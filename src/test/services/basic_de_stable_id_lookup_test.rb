# frozen_string_literal: true

require 'test_helper'
require 'tmpdir'

# DE rows -> loom rows when Accession is not unique: R make.unique copies (Flg, Flg.1, Flg.2) share Flg's
# Accession and Gene, and every gene missing from the DB has Accession "__unknown". New DE tables carry
# stable_id (/row_attrs/_StableID); older ones only ensembl_id / gene_name.
class BasicDeStableIdLookupTest < ActiveSupport::TestCase
  StubAnnot = Struct.new(:headers_json_value)

  PAIRWISE_WITH_STABLE = [
    'ensembl_id', 'gene_name', 'stable_id', 'log Fold-Change', 'p-value', 'FDR',
    'Avg. Exp. Group 1', 'Avg. Exp. Group 2', 'Tau', 'Specificity'
  ].freeze
  ALL_MARKERS_WITH_STABLE = [
    'Compared group', 'ensembl_id', 'gene_name', 'stable_id', 'log Fold-Change', 'p-value', 'FDR',
    'Avg. exp. (tested group)', 'Avg. exp. (other cells)', 'Tau', 'Specificity'
  ].freeze
  BULK_WITH_STABLE = [
    'ensembl_id', 'gene_name', 'stable_id', 'log Fold-Change', 'p-value', 'FDR',
    'Avg. Exp. Group 1', 'Avg. Exp. Group 2'
  ].freeze
  OLD_PAIRWISE = [
    'ensembl_id', 'gene_name', 'log Fold-Change', 'p-value', 'FDR',
    'Avg. Exp. Group 1', 'Avg. Exp. Group 2', 'Tau', 'Specificity'
  ].freeze

  # Loom rows: 0 Flg, 1 Gene1, 2 Flg.1 copy, 3 unkA, 4 Flg.2 copy, 5 dupU, 6 dupU, 7 Sox2, 8 Sox2 alias, 9 unkB
  # whose name is also another row's Original_Gene.
  ACC  = %w[ENSMUSG49999 ENSMUSG00001 ENSMUSG49999 __unknown ENSMUSG49999 __unknown __unknown ENSMUSG74637 ENSMUSG74637 __unknown].freeze
  GENE = %w[Flg Gene1 Flg unkA Flg dupU dupU Sox2 Sox2 unkB].freeze
  ORIG = %w[Flg Gene1 Flg.1 unkA Flg.2 dupU dupU Sox2 unkB Sox2ot].freeze
  SID  = %w[1009 1008 1007 1006 1005 1004 1003 1002 1001 1000].freeze

  def lookups
    {
      ensembl: Basic.de_index_lookup_from_vector(ACC),
      gene: Basic.de_unique_gene_name_lookup(GENE, ORIG),
      stable: Basic.de_stable_id_lookup_from_vector(SID)
    }
  end

  # Column-major DE matrix rows given as [ensembl_id, gene_name, (stable_id,) logfc] tuples.
  def matrix(rows, with_stable:)
    cols = rows.transpose
    metrics = [rows.map { 1.5 }, rows.map { 0.001 }, rows.map { 0.01 }, rows.map { 2.0 }, rows.map { 1.0 }, rows.map { 0.5 }, rows.map { 3.0 }]
    ids = with_stable ? cols[0, 3] : cols[0, 2]
    ids + metrics
  end

  test 'stable_id header is the row key, ensembl_id stays the ensembl column' do
    idc = Basic.de_identity_column_indices_for_extract_metadata(StubAnnot.new(PAIRWISE_WITH_STABLE.to_json), 10)
    assert_equal({ ensembl: 0, gene: 1, stable_id: 2 }, idc)
    pack = Basic.de_metric_source_indices_for_extract_metadata(StubAnnot.new(PAIRWISE_WITH_STABLE.to_json), 10)
    assert_equal [3, 4, 5, 6, 7], pack[:indices]
    assert_equal [8, 9], pack[:extra_indices]
    assert_equal 12, Basic.de_output_txt_expected_ncols(StubAnnot.new(PAIRWISE_WITH_STABLE.to_json))
  end

  test 'FindAllMarkers and bulk layouts with stable_id' do
    fam = StubAnnot.new(ALL_MARKERS_WITH_STABLE.to_json)
    assert_equal({ ensembl: 1, gene: 2, stable_id: 3 }, Basic.de_identity_column_indices_for_extract_metadata(fam, 11))
    pack = Basic.de_metric_source_indices_for_extract_metadata(fam, 11)
    assert_equal [4, 5, 6, 7, 8], pack[:indices]
    assert_equal [9, 10], pack[:extra_indices]

    bulk = StubAnnot.new(BULK_WITH_STABLE.to_json)
    assert_equal [3, 4, 5, 6, 7], Basic.de_metric_source_indices_for_extract_metadata(bulk, 8)[:indices]
    assert_equal 2, Basic.de_identity_column_indices_for_extract_metadata(bulk, 8)[:stable_id]
  end

  test 'without headers the column-count fallback finds the metrics of stable_id layouts' do
    none = StubAnnot.new(nil)
    assert_equal [3, 4, 5, 6, 7], Basic.de_metric_source_indices_for_extract_metadata(none, 10)[:indices] # pairwise
    assert_equal [3, 4, 5, 6, 7], Basic.de_metric_source_indices_for_extract_metadata(none, 8)[:indices]  # bulk
    pack = Basic.de_metric_source_indices_for_extract_metadata(none, 11)                                   # FindAllMarkers
    assert_equal [4, 5, 6, 7, 8], pack[:indices]
    assert_equal [9, 10], pack[:extra_indices]
  end

  test 'Java FindMarkers headers: stable_id is not taken for the Ensembl column' do
    idc = Basic.de_identity_column_indices_from_header_names(['stable_id', 'Original Gene', 'Gene', 'Ensembl', 'logfc', 'pval', 'fdr'])
    assert_equal({ ensembl: 3, gene: 2, stable_id: 0 }, idc)
  end

  test 'lookups keep only values held by one loom row and never match __unknown' do
    l = lookups
    assert_equal({ 'ENSMUSG00001' => 1 }, l[:ensembl])
    # Gene or Original_Gene, unique over both: Flg / Sox2 / dupU repeat, unkB is row 9's Gene and row 8's Original_Gene
    assert_equal({ 'Gene1' => 1, 'Flg.1' => 2, 'unkA' => 3, 'Flg.2' => 4, 'Sox2ot' => 9 }, l[:gene])
    assert_equal 10, l[:stable].size
    assert_equal 2, l[:stable]['1007']
    assert_equal({}, Basic.de_index_lookup_from_vector(%w[__unknown __UNKNOWN NA] + ['']))
  end

  test 'stable_id normalisation' do
    assert_equal '12', Basic.de_normalize_stable_id(12)
    assert_equal '12', Basic.de_normalize_stable_id(12.0)
    assert_equal '12', Basic.de_normalize_stable_id('12.0')
    assert_equal '12', Basic.de_normalize_stable_id(' 12 ')
    assert_nil Basic.de_normalize_stable_id(nil)
    assert_nil Basic.de_normalize_stable_id('NA')
    assert_nil Basic.de_normalize_stable_id(Float::NAN)
  end

  test 'new tables: every copy and every __unknown gene maps to its own loom row' do
    l = lookups
    rows = (0...10).map { |r| [ACC[r], GENE[r], SID[r]] }.reverse # DE order differs from loom order
    vals = matrix(rows, with_stable: true)
    idc = { ensembl: 0, gene: 1, stable_id: 2 }
    got = (0...10).map { |i| Basic.de_loom_gene_index_for_matrix_row(i, idc, vals, l[:ensembl], l[:gene], 10, stable_to_idx: l[:stable]) }
    assert_equal (0...10).to_a.reverse, got
  end

  test 'old tables: unique Accession or name resolves, repeated ones stay unresolved' do
    l = lookups
    rows = (0...10).map { |r| [ACC[r], GENE[r]] }
    vals = matrix(rows, with_stable: false)
    idc = { ensembl: 0, gene: 1, stable_id: nil }
    got = (0...10).map { |i| Basic.de_loom_gene_index_for_matrix_row(i, idc, vals, l[:ensembl], l[:gene], 10, stable_to_idx: l[:stable]) }
    # Flg copies, Sox2 pair, dupU pair: unresolved; unkB: its name is also row 8's Original_Gene -> unresolved
    assert_equal [nil, 1, nil, 3, nil, nil, nil, nil, nil, nil], got
  end

  test 'stable_id missing from the loom falls back to a unique Accession' do
    l = lookups
    vals = matrix([['ENSMUSG00001', 'Gene1', '999999']], with_stable: true)
    idc = { ensembl: 0, gene: 1, stable_id: 2 }
    assert_equal 1, Basic.de_loom_gene_index_for_matrix_row(0, idc, vals, l[:ensembl], l[:gene], 10, stable_to_idx: l[:stable])
  end

  test 'output.txt line: own row for a copy, empty index when unresolved, no __unknown Ensembl id' do
    l = lookups
    annot = StubAnnot.new(PAIRWISE_WITH_STABLE.to_json)
    idc = Basic.de_identity_column_indices_for_extract_metadata(annot, 10)
    pack = Basic.de_metric_source_indices_for_extract_metadata(annot, 10)
    vals = matrix([[ACC[4], GENE[4], SID[4]], [ACC[3], GENE[3], SID[3]]], with_stable: true)
    line = ->(i, v, ids) {
      Basic.de_output_txt_line_for_matrix_row(i, v, pack[:indices], ids, ACC, GENE, {}, l[:ensembl], l[:gene], 10,
                                              extra_metric_idxs: pack[:extra_indices], stable_to_idx: l[:stable])
    }
    copy = line.call(0, vals, idc).split("\t", -1)
    assert_equal ['4', 'ENSMUSG49999', 'Flg'], copy[0, 3]
    assert_equal 12, copy.size
    unknown = line.call(1, vals, idc).split("\t", -1)
    assert_equal ['3', '', 'unkA'], unknown[0, 3]

    old_idc = { ensembl: 0, gene: 1, stable_id: nil }
    old_vals = matrix([[ACC[2], GENE[2]]], with_stable: false)
    old_pack = Basic.de_metric_source_indices_for_extract_metadata(StubAnnot.new(OLD_PAIRWISE.to_json), 9)
    old = Basic.de_output_txt_line_for_matrix_row(0, old_vals, old_pack[:indices], old_idc, ACC, GENE, {}, l[:ensembl], l[:gene], 10,
                                                  extra_metric_idxs: old_pack[:extra_indices], stable_to_idx: l[:stable]).split("\t", -1)
    assert_equal ['', 'ENSMUSG49999', 'Flg'], old[0, 3]
    assert_equal '1.500', old[5]
  end

  test 'output.txt line is dropped when the loom vectors could not be read' do
    vals = matrix([['ENSMUSG00001', 'Gene1', '1008']], with_stable: true)
    idc = { ensembl: 0, gene: 1, stable_id: 2 }
    assert_nil Basic.de_output_txt_line_for_matrix_row(0, vals, [3, 4, 5, 6, 7], idc, nil, nil, {}, {}, {}, 0, stable_to_idx: {})
  end

  test 'gene list rows: stable id from the Gene index, stale v1 output.txt ignored' do
    stable = %w[1009 1008 1007]
    assert_equal '1007', Basic.de_gene_list_row_stable_id(stable, '2')
    assert_nil Basic.de_gene_list_row_stable_id(stable, '')
    assert_nil Basic.de_gene_list_row_stable_id(stable, '3')
    assert_nil Basic.de_gene_list_row_stable_id(nil, '1')

    Dir.mktmpdir do |dir|
      out = File.join(dir, 'output.txt')
      File.write(out, "0\tENSMUSG49999\tFlg\t\t\t1.5\t0.001\t0.01\t2\t1\t0.5\t3\n")
      annot = StubAnnot.new(PAIRWISE_WITH_STABLE.to_json)
      assert Basic.de_output_txt_gene_index_trusted?(out) # legacy positional layout: no marker
      File.write(File.join(dir, 'output.layout'), "gene_identity_from_matrix_v1\n")
      refute Basic.de_output_txt_gene_index_trusted?(out)
      assert Basic.de_output_txt_needs_rebuild?(out, annot) # v1 Gene index: first row per Accession
      File.write(File.join(dir, 'output.layout'), "#{Basic::DE_OUTPUT_TXT_LAYOUT_IDENTITY}\n")
      assert Basic.de_output_txt_gene_index_trusted?(out)
      refute Basic.de_output_txt_needs_rebuild?(out, annot)
      assert_nil Basic.de_gene_list_loom_stable_ids(dir, nil, nil, output_txt: out) # no run: no loom
    end
  end

  test 'DE gene set entries: one per stable id, __unknown stored as empty ensembl_id' do
    lines = [
      "4\tENSMUSG49999\tFlg\t\t\t1.5\t0.001\t0.01\t2\t1\n",
      "2\tENSMUSG49999\tFlg\t\t\t1.4\t0.001\t0.01\t2\t1\n",
      "3\t__unknown\tunkA\t\t\t1.3\t0.001\t0.01\t2\t1\n",
      "\tENSMUSG74637\tSox2\t\t\t1.2\t0.001\t0.01\t2\t1\n",
      "\tENSMUSG74637\tSox2\t\t\t1.1\t0.001\t0.01\t2\t1\n",
      "1\tENSMUSG00001\tGene1\t\t\t-1.0\t0.001\t0.01\t2\t1\n"
    ]
    filtered = { 0 => true, 1 => true, 2 => true, 3 => true, 4 => true }
    genes = Basic.de_gene_set_genes_from_output_txt_lines(lines, filtered, SID)
    assert_equal [
      { symbol: 'Flg', ensembl_id: 'ENSMUSG49999', stable_id: '1005' },
      { symbol: 'Flg', ensembl_id: 'ENSMUSG49999', stable_id: '1007' },
      { symbol: 'unkA', ensembl_id: '', stable_id: '1006' },
      { symbol: 'Sox2', ensembl_id: 'ENSMUSG74637', stable_id: '' }
    ], genes
  end
end
