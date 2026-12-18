# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'
require 'stringio'
require 'zlib'

class ExternalCatalogGeoRawArchiveTest < ActiveSupport::TestCase
  Archive = ExternalCatalog::GeoRawArchive

  # GSE246140: each sample as an MTX (with CSV gene / cell tables) and as an H5AD.
  FILELIST = <<~TXT
    #Archive/File\tName\tTime\tSize\tType
    Archive\tGSE246140_RAW.tar\t10/15/2024 00:27:09\t145489920\tTAR
    File\tGSM7857100_10k_DGE.mtx.gz\t10/24/2023 14:32:54\t16836780\tMTX
    File\tGSM7857100_10k_all_genes.csv.gz\t10/24/2023 14:32:54\t806551\tCSV
    File\tGSM7857100_10k_anndata.h5ad.gz\t10/24/2023 14:33:03\t72810678\tH5AD
    File\tGSM7857101_5k_DGE.mtx.gz\t10/24/2023 14:33:07\t9837686\tMTX
    File\tGSM7857101_5k_all_genes.csv.gz\t10/24/2023 14:33:07\t806550\tCSV
    File\tGSM7857102_peaks.bed.gz\t10/24/2023 14:33:07\t1000\tBED
  TXT

  test 'filelist members and datasets, one per matrix' do
    members = Archive.parse_filelist(FILELIST)
    assert_equal 6, members.size
    assert_equal({ 'name' => 'GSM7857100_10k_DGE.mtx.gz', 'bytes' => 16_836_780, 'type' => 'MTX' }, members.first)

    datasets = Archive.datasets(members)
    assert_equal %w[GSM7857100_10k_DGE GSM7857100_10k_anndata GSM7857101_5k_DGE], datasets.map { |d| d['name'] }
    assert_equal %w[mtx h5ad mtx], datasets.map { |d| d['matrices'].first['kind'] }
  end

  # GSE296540 / GSE318038: triplets, several per sample; an MTX dataset counts its barcodes / features bytes.
  test 'MTX triplets are one dataset each, with their sidecars' do
    members = [
      { 'name' => 'GSM1_24h_CVB_barcodes.tsv.gz', 'bytes' => 1 }, { 'name' => 'GSM1_24h_CVB_features.tsv.gz', 'bytes' => 2 },
      { 'name' => 'GSM1_24h_CVB_matrix.mtx.gz', 'bytes' => 100 },
      { 'name' => 'GSM1_24h_IFNa_barcodes.tsv.gz', 'bytes' => 1 }, { 'name' => 'GSM1_24h_IFNa_features.tsv.gz', 'bytes' => 2 },
      { 'name' => 'GSM1_24h_IFNa_matrix.mtx.gz', 'bytes' => 200 }
    ]
    datasets = Archive.datasets(members)
    assert_equal [%w[GSM1_24h_CVB 103], %w[GSM1_24h_IFNa 203]], datasets.map { |d| [d['name'], d['bytes'].to_s] }
  end

  # GSE275394: one 10x folder per sample as a nested tar.gz; GSE281038: dense per-sample count matrices.
  test 'nested archives always, dense text matrices only when asked' do
    members = [
      { 'name' => 'GSM8476253_P17NOX.tar.gz', 'bytes' => 10 },
      { 'name' => 'GSM8609669_SMARTseq2_filtered_counts_matrix.txt.gz', 'bytes' => 20 },
      { 'name' => 'GSM8609669_smartseq_metadata.txt.gz', 'bytes' => 1 },
      { 'name' => 'GSM8609670_H3K27ac.bigWig', 'bytes' => 30 }
    ]
    assert_equal [%w[GSM8476253_P17NOX archive]], Archive.datasets(members).map { |d| [d['name'], d['matrices'].first['kind']] }
    assert_equal %w[archive table], Archive.datasets(members, tables: true).map { |d| d['matrices'].first['kind'] }
  end

  test 'tar offsets from the filelist sizes' do
    members = [{ 'name' => 'a', 'bytes' => 1 }, { 'name' => 'b', 'bytes' => 512 }, { 'name' => 'c', 'bytes' => 0 }]
    assert_equal({ 'a' => 0, 'b' => 1024, 'c' => 2048 }, Archive.member_offsets(members))
  end

  test 'MTX dimensions from a gzipped or plain head' do
    mtx = "%%MatrixMarket matrix coordinate integer general\n%metadata_json: {}\n32285 100171 45818389\n1 1 3\n"
    io = StringIO.new
    gz = Zlib::GzipWriter.new(io)
    gz.write(mtx)
    gz.finish
    # Only the head of the member is read: a truncated gzip stream still gives the dimension line.
    assert_equal [32_285, 100_171, 45_818_389], Archive.mtx_dims_from_head(io.string.byteslice(0, io.string.bytesize - 4))
    assert_equal [32_285, 100_171, 45_818_389], Archive.mtx_dims_from_head(mtx)
    assert_nil Archive.mtx_dims_from_head("not a matrix\n")
  end

  test 'MTX dimensions through range requests, checked against the tar header' do
    members = Archive.parse_filelist(FILELIST)
    datasets = Archive.datasets(members)
    calls = []
    Archive.stub(:read_mtx_dims, ->(_url, offset, name) { calls << [offset, name]; [100, 200, 300] }) do
      Archive.add_mtx_dims!('https://example.com/GSE246140_RAW.tar', members, datasets)
    end
    assert_equal [[0, 'GSM7857100_10k_DGE.mtx.gz'], [Archive.member_offsets(members)['GSM7857101_5k_DGE.mtx.gz'], 'GSM7857101_5k_DGE.mtx.gz']], calls
    assert_equal [100, 200, 300], datasets.first['matrices'].first.values_at('nber_rows', 'nber_cols', 'nnz')
    assert_nil datasets.second['matrices'].first['nber_rows'] # the H5AD: size only

    # A compressed archive cannot be reached by offset.
    fresh = Archive.datasets(members)
    Archive.add_mtx_dims!('https://example.com/x.tar.gz', members, fresh)
    assert_nil fresh.first['matrices'].first['nber_rows']
  end
end
