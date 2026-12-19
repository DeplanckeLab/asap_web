# frozen_string_literal: true

require 'logger'
require 'test_helper'

class ExternalCatalogGeoCatalogTest < ActiveSupport::TestCase
  setup do
    @catalog = ExternalCatalog::GeoCatalog.new(logger: Logger.new(File::NULL))
  end

  test 'entry_from_summary skips bulk series with only series_matrix' do
    summary = {
      'accession' => 'GSE999001',
      'title' => 'Bulk RNA-seq of liver',
      'ftplink' => 'ftp://ftp.ncbi.nlm.nih.gov/geo/series/GSE999nnn/GSE999001/',
      'gdstype' => 'Expression profiling by high throughput sequencing',
      'n_samples' => 12,
      'taxon' => 'Homo sapiens',
      'taxid' => '9606'
    }
    @catalog.define_singleton_method(:list_geo_files) do |_ftp, _accession|
      [{ name: 'GSE999001_series_matrix.txt.gz', url: 'https://example.com/sm.txt.gz', filesize: 0 }]
    end
    assert_nil @catalog.send(:entry_from_summary, summary, mode: 'bulk')
  end

  test 'entry_from_summary catalogs bulk counts table with n_samples and filesize' do
    summary = {
      'accession' => 'GSE999002',
      'title' => 'Bulk RNA-seq of kidney',
      'ftplink' => 'ftp://ftp.ncbi.nlm.nih.gov/geo/series/GSE999nnn/GSE999002/',
      'gdstype' => 'Expression profiling by high throughput sequencing',
      'n_samples' => 18,
      'taxon' => 'Homo sapiens',
      'taxid' => '9606',
      'pubmedids' => []
    }
    @catalog.define_singleton_method(:list_geo_files) do |_ftp, _accession|
      [
        {
          name: 'GSE999002_series_matrix.txt.gz',
          url: 'https://example.com/sm.txt.gz',
          filesize: 0
        },
        {
          name: 'GSE999002_gene_counts.txt.gz',
          url: 'https://example.com/counts.txt.gz',
          filesize: 0
        }
      ]
    end
    @catalog.define_singleton_method(:remote_filesize) { |_url| 1_234_567 }

    entry = @catalog.send(:entry_from_summary, summary, mode: 'bulk')
    assert entry
    assert_equal 'bulk', entry.project_type_tag
    assert_equal :counts_table, entry.format_kind
    assert_equal 'GSE999002_gene_counts.txt.gz', entry.filename
    assert_equal 18, entry.n_obs
    assert_equal 1_234_567, entry.filesize
  end

  test 'entry_from_summary skips bulk series with fewer than 2 samples' do
    summary = {
      'accession' => 'GSE999003',
      'title' => 'Bulk RNA-seq single sample',
      'ftplink' => 'ftp://ftp.ncbi.nlm.nih.gov/geo/series/GSE999nnn/GSE999003/',
      'gdstype' => 'Expression profiling by high throughput sequencing',
      'n_samples' => 1,
      'taxon' => 'Homo sapiens',
      'taxid' => '9606'
    }
    listed = false
    @catalog.define_singleton_method(:list_geo_files) do |_ftp, _accession|
      listed = true
      [{ name: 'GSE999003_counts.txt.gz', url: 'https://example.com/c.txt.gz', filesize: 1_000_000 }]
    end
    assert_nil @catalog.send(:entry_from_summary, summary, mode: 'bulk')
    assert_equal false, listed
  end

  test 'entry_from_summary keeps bulk series with 2 samples' do
    summary = {
      'accession' => 'GSE999005',
      'title' => 'Bulk RNA-seq two samples',
      'ftplink' => 'ftp://ftp.ncbi.nlm.nih.gov/geo/series/GSE999nnn/GSE999005/',
      'gdstype' => 'Expression profiling by high throughput sequencing',
      'n_samples' => 2,
      'taxon' => 'Homo sapiens',
      'taxid' => '9606',
      'pubmedids' => []
    }
    @catalog.define_singleton_method(:list_geo_files) do |_ftp, _accession|
      [{ name: 'GSE999005_counts.txt.gz', url: 'https://example.com/c.txt.gz', filesize: 500_000 }]
    end
    entry = @catalog.send(:entry_from_summary, summary, mode: 'bulk')
    assert entry
    assert_equal 2, entry.n_obs
  end

  test 'entry_from_summary only_bulk_samples skips other sample counts before FTP' do
    summary = {
      'accession' => 'GSE999006',
      'title' => 'Bulk RNA-seq four samples',
      'ftplink' => 'ftp://ftp.ncbi.nlm.nih.gov/geo/series/GSE999nnn/GSE999006/',
      'gdstype' => 'Expression profiling by high throughput sequencing',
      'n_samples' => 4,
      'taxon' => 'Homo sapiens',
      'taxid' => '9606'
    }
    listed = false
    @catalog.define_singleton_method(:list_geo_files) do |_ftp, _accession|
      listed = true
      [{ name: 'GSE999006_counts.txt.gz', url: 'https://example.com/c.txt.gz', filesize: 500_000 }]
    end
    assert_nil @catalog.send(:entry_from_summary, summary, mode: 'bulk', only_bulk_samples: 2)
    assert_equal false, listed
  end

  test 'entry_from_summary skips tiny bulk archive_table files' do
    summary = {
      'accession' => 'GSE999004',
      'title' => 'Bulk RNA-seq with empty RAW.tar',
      'ftplink' => 'ftp://ftp.ncbi.nlm.nih.gov/geo/series/GSE999nnn/GSE999004/',
      'gdstype' => 'Expression profiling by high throughput sequencing',
      'n_samples' => 4,
      'taxon' => 'Homo sapiens',
      'taxid' => '9606',
      'pubmedids' => []
    }
    @catalog.define_singleton_method(:list_geo_files) do |_ftp, _accession|
      [{ name: 'GSE999004_RAW.tar', url: 'https://example.com/RAW.tar', filesize: 10_240 }]
    end
    assert_nil @catalog.send(:entry_from_summary, summary, mode: 'bulk')
  end

  test 'each skips accessions in skip_accessions before FTP listing' do
    listed = []
    @catalog.define_singleton_method(:esearch_ids) { |**_| %w[1] }
    @catalog.define_singleton_method(:esummary) do |_ids|
      [{
        'accession' => 'GSE888001',
        'title' => 'Bulk RNA-seq',
        'ftplink' => 'ftp://ftp.ncbi.nlm.nih.gov/geo/series/GSE888nnn/GSE888001/',
        'gdstype' => 'Expression profiling by high throughput sequencing',
        'n_samples' => 4,
        'taxon' => 'Homo sapiens',
        'taxid' => '9606'
      }]
    end
    @catalog.define_singleton_method(:list_geo_files) do |_ftp, accession|
      listed << accession
      [{ name: 'GSE888001_counts.txt.gz', url: 'https://example.com/c.txt.gz', filesize: 10 }]
    end

    yielded = []
    @catalog.each(mode: 'bulk', skip_accessions: ['GSE888001']) { |e| yielded << e }
    assert_empty yielded
    assert_empty listed

    @catalog.each(mode: 'bulk', skip_accessions: []) { |e| yielded << e }
    assert_equal 1, yielded.size
    assert_equal ['GSE888001'], listed
  end

  test 'eutils_get_json retries on HTTP 429 then succeeds' do
    calls = 0
    @catalog.define_singleton_method(:sleep) { |_s| }
    @catalog.define_singleton_method(:throttle_eutils!) { }
    @catalog.define_singleton_method(:perform_eutils_get) do |_url, query:|
      calls += 1
      if calls == 1
        Struct.new(:code, :body).new(429, 'slow down').tap do |r|
          r.define_singleton_method(:success?) { false }
        end
      else
        Struct.new(:code, :body).new(200, '{"ok":true}').tap do |r|
          r.define_singleton_method(:success?) { true }
        end
      end
    end

    body = @catalog.send(:eutils_get_json, 'esearch.fcgi', { db: 'gds' }, label: 'test')
    assert_equal({ 'ok' => true }, body)
    assert_equal 2, calls
  end

  test 'entry_from_summary catalogs SC MTX when barcodes and features companions exist' do
    summary = {
      'accession' => 'GSE999010',
      'title' => 'Single-cell RNA-seq of cortex',
      'ftplink' => 'ftp://ftp.ncbi.nlm.nih.gov/geo/series/GSE999nnn/GSE999010/',
      'gdstype' => 'Expression profiling by high throughput sequencing',
      'taxon' => 'Homo sapiens',
      'taxid' => '9606',
      'pubmedids' => []
    }
    @catalog.define_singleton_method(:list_geo_files) do |_ftp, _accession|
      [
        {
          name: 'GSM1_matrix.mtx.gz',
          url: 'https://example.com/GSM1_matrix.mtx.gz',
          filesize: 100
        },
        {
          name: 'GSM1_barcodes.tsv.gz',
          url: 'https://example.com/GSM1_barcodes.tsv.gz',
          filesize: 10
        },
        {
          name: 'GSM1_features.tsv.gz',
          url: 'https://example.com/GSM1_features.tsv.gz',
          filesize: 10
        }
      ]
    end

    entry = @catalog.send(:entry_from_summary, summary, mode: 'sc')
    assert entry
    assert_equal :mtx, entry.format_kind
    assert_equal 'GSM1_matrix.mtx.gz', entry.filename
    assert_equal 2, entry.companion_files.size
    assert_equal 'barcodes', entry.companion_files.first[:role]
    assert_equal 'https://example.com/GSM1_barcodes.tsv.gz', entry.companion_files.first[:url]
  end

  test 'entry_from_summary skips SC MTX without companion files' do
    summary = {
      'accession' => 'GSE999011',
      'title' => 'Single-cell RNA-seq lone matrix',
      'ftplink' => 'ftp://ftp.ncbi.nlm.nih.gov/geo/series/GSE999nnn/GSE999011/',
      'gdstype' => 'Expression profiling by high throughput sequencing',
      'taxon' => 'Homo sapiens',
      'taxid' => '9606'
    }
    @catalog.define_singleton_method(:list_geo_files) do |_ftp, _accession|
      [{ name: 'matrix.mtx.gz', url: 'https://example.com/matrix.mtx.gz', filesize: 100 }]
    end

    assert_nil @catalog.send(:entry_from_summary, summary, mode: 'sc')
  end

  test 'eutils JSON with raw control characters in strings still parses' do
    body = %({"result": {"uids": ["1"], "1": {"summary": "a\tb\nc"}}})
    assert_raises(JSON::ParserError) { JSON.parse(body) }
    assert_equal 'a b c', @catalog.send(:parse_eutils_json, body).dig('result', '1', 'summary')
  end

  # GSE296540: neutral title, "single-cell" only in the description, matrices only inside RAW.tar.
  def gse296540_like_summary(overrides = {})
    {
      'accession' => 'GSE999020',
      'title' => 'A High-Resolution Map Predicts Lineage and Birth Order Underlying Neuronal Identity',
      'summary' => 'We have used single-cell RNA-sequencing to profile dissected central brains.',
      'ftplink' => 'ftp://ftp.ncbi.nlm.nih.gov/geo/series/GSE999nnn/GSE999020/',
      'gdstype' => 'Expression profiling by high throughput sequencing',
      'suppfile' => 'MTX, TSV',
      'n_samples' => 4,
      'taxon' => 'Drosophila melanogaster',
      'taxid' => '7227',
      'pubmedids' => []
    }.merge(overrides)
  end

  def stub_raw_tar_only(size: 498_964_480, filelist: nil)
    @catalog.define_singleton_method(:list_geo_files) do |_ftp, _accession|
      files = [{ name: 'GSE999020_RAW.tar', url: 'https://example.com/GSE999020_RAW.tar', filesize: size }]
      files << { name: 'filelist.txt', url: 'https://example.com/filelist.txt', filesize: 0 } if filelist
      files
    end
    return unless filelist

    @catalog.define_singleton_method(:raw_archive_listing) do |_url, tables: false|
      members = ExternalCatalog::GeoRawArchive.parse_filelist(filelist)
      [members, ExternalCatalog::GeoRawArchive.datasets(members, tables: tables)]
    end
    # MTX headers: 32,285 genes, 1,000 cells per sample.
    @catalog.define_singleton_method(:raw_archive_mtx_dims!) do |_url, _members, datasets|
      datasets.each do |d|
        d['matrices'].each { |m| m.merge!('nber_rows' => 32_285, 'nber_cols' => 1000, 'nnz' => 5000) if m['kind'] == 'mtx' }
      end
    end
  end

  # GSE296540's filelist.txt, two of its four samples.
  RAW_FILELIST = <<~TXT
    #Archive/File	Name	Time	Size	Type
    Archive	GSE999020_RAW.tar	01/12/2026 10:38:11	498964480	TAR
    File	GSM8972280_FemaleBrainRep1_barcodes.tsv.gz	07/12/2022 07:49:01	161643	TSV
    File	GSM8972280_FemaleBrainRep1_features.tsv.gz	07/12/2022 08:56:19	115176	TSV
    File	GSM8972280_FemaleBrainRep1_matrix.mtx.gz	07/12/2022 08:56:19	102602801	MTX
    File	GSM8972281_FemaleBrainRep2_barcodes.tsv.gz	07/12/2022 07:50:57	177246	TSV
    File	GSM8972281_FemaleBrainRep2_features.tsv.gz	07/12/2022 08:56:33	115176	TSV
    File	GSM8972281_FemaleBrainRep2_matrix.mtx.gz	07/12/2022 08:56:33	110520588	MTX
  TXT

  test 'entry_from_summary catalogs a single-cell RAW.tar series as sc, not bulk' do
    stub_raw_tar_only(filelist: RAW_FILELIST)
    assert_nil @catalog.send(:entry_from_summary, gse296540_like_summary, mode: 'bulk')

    entry = @catalog.send(:entry_from_summary, gse296540_like_summary, mode: 'sc')
    assert entry
    assert_equal 'sc', entry.project_type_tag
    assert_equal :archive_table, entry.format_kind
    assert_equal 'GSE999020_RAW.tar', entry.filename
    assert_nil entry.n_obs
    # Counted from filelist.txt, not from the series' sample count (4).
    assert_equal 2, entry.n_datasets
    assert_equal %w[GSM8972280_FemaleBrainRep1 GSM8972281_FemaleBrainRep2], entry.datasets.map { |d| d['name'] }

    candidate = ExternalCatalogCandidate.upsert_from_entry!(entry)
    assert_equal 2, candidate.reload.n_datasets
    assert_equal 2, candidate.to_entry.n_datasets
    matrix = candidate.archive_datasets.first['matrices'].first
    assert_equal 'GSM8972280_FemaleBrainRep1_matrix.mtx.gz', matrix['file']
    assert_equal [32_285, 1000], [matrix['nber_rows'], matrix['nber_cols']]
    assert_equal 2, candidate.archive_matrices_with_dims.size
  ensure
    ExternalCatalogCandidate.where(source: 'geo', external_id: 'GSE999020').delete_all
  end

  test 'without filelist.txt the RAW.tar datasets stay unknown' do
    stub_raw_tar_only
    entry = @catalog.send(:entry_from_summary, gse296540_like_summary, mode: 'sc')
    assert_equal :archive_table, entry.format_kind
    assert_nil entry.n_datasets
    assert_nil entry.datasets
  end

  test 'a RAW.tar whose filelist lists no matrix is no single-cell archive' do
    stub_raw_tar_only(filelist: "#Archive/File\tName\tTime\tSize\tType\nFile\tGSM1_peaks.bed.gz\tx\t1000\tBED\n")
    assert_nil @catalog.send(:entry_from_summary, gse296540_like_summary('title' => 'Single-cell atlas'), mode: 'sc')
  end

  # GSE294341: a lone top-level MTX (only cell metadata beside it), the per-sample triplets in the RAW.tar.
  test 'a lone MTX without companions falls back to the RAW.tar' do
    stub_raw_tar_only(filelist: RAW_FILELIST)
    @catalog.define_singleton_method(:list_geo_files) do |_ftp, _accession|
      [
        { name: 'GSE999020_RAW.tar', url: 'https://example.com/GSE999020_RAW.tar', filesize: 498_964_480 },
        { name: 'GSE999020_UMI_counts.mtx.gz', url: 'https://example.com/umi.mtx.gz', filesize: 1000 },
        { name: 'GSE999020_cells_metadata.csv.gz', url: 'https://example.com/meta.csv.gz', filesize: 1000 },
        { name: 'filelist.txt', url: 'https://example.com/filelist.txt', filesize: 0 }
      ]
    end
    entry = @catalog.send(:entry_from_summary, gse296540_like_summary, mode: 'sc')
    assert_equal 'GSE999020_RAW.tar', entry.filename
    assert_equal 2, entry.n_datasets
  end

  test 'single-cell matrix types in suppfile mark a series sc without any wording' do
    stub_raw_tar_only
    summary = gse296540_like_summary('summary' => 'We profiled central brains.', 'suppfile' => 'H5AD')
    assert_equal 'sc', @catalog.send(:entry_from_summary, summary, mode: 'all').project_type_tag

    bulk = gse296540_like_summary('summary' => 'We profiled central brains.', 'suppfile' => 'TXT')
    assert_equal 'bulk', @catalog.send(:entry_from_summary, bulk, mode: 'all').project_type_tag
  end

  # A bulk series whose description only mentions single-cell work (no single-cell matrix) stays bulk.
  test 'description-only single-cell series without a single-cell matrix falls back to bulk' do
    @catalog.define_singleton_method(:list_geo_files) do |_ftp, _accession|
      [{ name: 'GSE999020_counts.txt.gz', url: 'https://example.com/GSE999020_counts.txt.gz', filesize: 5000 }]
    end
    summary = gse296540_like_summary('suppfile' => 'TXT', 'n_samples' => 6)

    %w[bulk all].each do |mode|
      entry = @catalog.send(:entry_from_summary, summary, mode: mode)
      assert entry, mode
      assert_equal 'bulk', entry.project_type_tag
      assert_equal :counts_table, entry.format_kind
      assert_equal 6, entry.n_obs
      assert_nil entry.n_datasets
    end
    assert_nil @catalog.send(:entry_from_summary, summary, mode: 'sc')
    # Too few samples for a bulk project: nothing.
    assert_nil @catalog.send(:entry_from_summary, summary.merge('n_samples' => 1), mode: 'all')

    # A single-cell title is firm: never bulk, even without a single-cell matrix.
    titled = summary.merge('title' => 'Single-cell atlas of the fly brain')
    %w[bulk all sc].each { |mode| assert_nil @catalog.send(:entry_from_summary, titled, mode: mode), mode }
  end

  test 'single-cell RAW.tar is skipped without a matrix suppfile type or when tiny' do
    stub_raw_tar_only
    assert_nil @catalog.send(:entry_from_summary, gse296540_like_summary('suppfile' => 'BAM, FASTQ'), mode: 'sc')

    stub_raw_tar_only(size: 10_240)
    assert_nil @catalog.send(:entry_from_summary, gse296540_like_summary, mode: 'sc')
  end
end
