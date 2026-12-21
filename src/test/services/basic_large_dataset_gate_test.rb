# frozen_string_literal: true

require 'test_helper'

class BasicLargeDatasetGateTest < ActiveSupport::TestCase
  setup do
    @prev_env = ENV['ASAP_LARGE_DATASET_MIN_CELLS']
  end

  teardown do
    if @prev_env.nil?
      ENV.delete('ASAP_LARGE_DATASET_MIN_CELLS')
    else
      ENV['ASAP_LARGE_DATASET_MIN_CELLS'] = @prev_env
    end
  end

  test 'large_dataset_min_cells defaults to 100000 when ENV unset' do
    ENV.delete('ASAP_LARGE_DATASET_MIN_CELLS')
    assert_equal 100_000, Basic.large_dataset_min_cells
  end

  test 'large_dataset_min_cells reads positive ENV integer' do
    ENV['ASAP_LARGE_DATASET_MIN_CELLS'] = '50000'
    assert_equal 50_000, Basic.large_dataset_min_cells
  end

  test 'large_dataset_min_cells falls back on blank or invalid ENV' do
    ENV['ASAP_LARGE_DATASET_MIN_CELLS'] = ''
    assert_equal 100_000, Basic.large_dataset_min_cells
    ENV['ASAP_LARGE_DATASET_MIN_CELLS'] = 'nope'
    assert_equal 100_000, Basic.large_dataset_min_cells
    ENV['ASAP_LARGE_DATASET_MIN_CELLS'] = '0'
    assert_equal 100_000, Basic.large_dataset_min_cells
  end

  test 'large_dataset? uses ENV threshold' do
    ENV['ASAP_LARGE_DATASET_MIN_CELLS'] = '100'
    assert_not Basic.large_dataset?(99)
    assert Basic.large_dataset?(100)
    assert Basic.large_dataset?(101)
  end

  test 'method_allowed_for_large_dataset? allows all methods below threshold' do
    ENV['ASAP_LARGE_DATASET_MIN_CELLS'] = '100000'
    step = Step.new(name: 'scaling', attrs_json: '{}')
    method = StdMethod.new(name: 'seurat', step_id: nil, obj_attrs_json: '{}')
    method.define_singleton_method(:step) { step }

    assert Basic.method_allowed_for_large_dataset?(method, 99_999)
  end

  test 'method_allowed_for_large_dataset? allows step flagged large_dataset_ok' do
    ENV['ASAP_LARGE_DATASET_MIN_CELLS'] = '100000'
    step = Step.new(
      name: 'cell_filtering',
      attrs_json: JSON.generate(Basic::LARGE_DATASET_OK_ATTR => true)
    )
    method = StdMethod.new(name: 'qc_plots', obj_attrs_json: '{}')
    method.define_singleton_method(:step) { step }

    assert Basic.method_allowed_for_large_dataset?(method, 200_000)
  end

  test 'method_allowed_for_large_dataset? allows method flagged large_dataset_ok' do
    ENV['ASAP_LARGE_DATASET_MIN_CELLS'] = '100000'
    step = Step.new(name: 'de', attrs_json: '{}')
    method = StdMethod.new(
      name: 't_test_approx',
      obj_attrs_json: JSON.generate(Basic::LARGE_DATASET_OK_ATTR => true)
    )
    method.define_singleton_method(:step) { step }

    assert Basic.method_allowed_for_large_dataset?(method, 200_000)
  end

  test 'method_allowed_for_large_dataset? blocks unflagged methods above threshold' do
    ENV['ASAP_LARGE_DATASET_MIN_CELLS'] = '100000'
    step = Step.new(name: 'scaling', attrs_json: '{}')
    method = StdMethod.new(name: 'seurat', obj_attrs_json: '{}')
    method.define_singleton_method(:step) { step }

    assert_not Basic.method_allowed_for_large_dataset?(method, 200_000)
  end

  test 'large_dataset_block_message includes threshold and selected cell count' do
    ENV['ASAP_LARGE_DATASET_MIN_CELLS'] = '100000'
    msg = Basic.large_dataset_block_message(370_115)
    assert_match(/100,000/, msg)
    assert_match(/370,115/, msg)
    assert_match(/selected input/i, msg)
    assert_match(/cell filtering/i, msg)
    assert_match(/\ASome methods of this step/, msg)
  end

  test 'large_dataset_block_message names the blocked method when given' do
    ENV['ASAP_LARGE_DATASET_MIN_CELLS'] = '100000'
    msg = Basic.large_dataset_block_message(370_115, 'DESeq2')
    assert_match(/\ADESeq2 is not available/, msg)
    assert_match(/370,115/, msg)
  end

  test 'a closed method gives its own reason, others say they were not tested' do
    ENV['ASAP_LARGE_DATASET_MIN_CELLS'] = '100000'
    deseq2 = StdMethod.new(name: 'deseq2')
    other = StdMethod.new(name: 'some_method')
    assert_match(/loads the whole matrix into memory\. Choose another method/,
                 Basic.large_dataset_block_message(370_115, 'DESeq2', std_method: deseq2))
    assert_equal 'not offered from 100,000 cells: it loads the whole matrix into memory',
                 Basic.large_dataset_method_unavailable_reason(deseq2)
    assert_equal 'not offered from 100,000 cells: not tested on this many cells',
                 Basic.large_dataset_method_unavailable_reason(other)
  end

  test 'large_dataset_step_notice names the greyed-out methods' do
    ENV['ASAP_LARGE_DATASET_MIN_CELLS'] = '100000'
    msg = Basic.large_dataset_step_notice(1_306_127, %w[DESeq2 M3Drop])
    assert_match(/\AFrom 100,000 cells \(the selected input has 1,306,127 cells\), these methods are not offered: DESeq2, M3Drop\./, msg)
    assert_match(/this method is not offered: DESeq2\./, Basic.large_dataset_step_notice(1_306_127, %w[DESeq2]))
  end

  test 'large_dataset_ok flags cover the methods tested at 1M cells and leave DESeq2 and integration out' do
    specs = LargeDatasetOkV8Flags::STD_METHOD_SPECS
    [
      %w[de t_test_approx], %w[de wilcoxon], %w[umap seurat], %w[tsne scanpy], %w[normalization seurat_sct],
      %w[clustering seurat_leiden], %w[pca_sc seurat], %w[doublet_calling scrublet],
      %w[jackstraw jackstraw] # 84 s for 200 PCs at 1M cells (benchmark of 21 Dec 2026)
    ].each do |step_name, method_name|
      assert_includes specs.map { |s| s.slice(:step_name, :method_name) }, { step_name: step_name, method_name: method_name }
    end
    # Rows created before the tasks renamed these methods (4-5 July 2026) keep their names
    assert_includes specs, { step_name: 'umap', method_name: 'seurat', aliases: %w[seurat_umap] }
    # LogNormalize: the live row is seurat_log, the seurat row is obsolete on dev and prod
    assert_includes specs, { step_name: 'normalization', method_name: 'seurat_log', aliases: %w[seurat] }
    names = specs.map { |s| s[:method_name] }
    assert_not_includes names, 'deseq2'
    # Integration is a Parsing method (`integration`) choosing Harmony / CCA / RPCA / Uncorrected from the project's
    # attributes: no row of a step named integration to flag, and the gate never sees it
    assert_not_includes specs.map { |s| s[:step_name] }, 'integration'
    assert_not_includes LargeDatasetOkV8Flags::STEP_NAMES, 'integration'
    %w[cca rpca].each do |m|
      assert_equal 'not tested on this many cells', Basic.large_dataset_closed_reason(StdMethod.new(name: m))
    end
    assert_equal specs.uniq.size, specs.size
    # Gene lists and gene sets only, never the cell matrix
    assert_includes LargeDatasetOkV8Flags::STEP_NAMES, 'marker_enrich'
  end

  test 'large_dataset_ok flags every row named after the spec, the live one and its obsolete twin' do
    hex = SecureRandom.hex(4)
    image = register_for_test_cleanup(DockerImage.create!(name: "test/asap_run_ldo_#{hex}", tag: 'v8',
                                                          full_name: "test/asap_run_ldo_#{hex}:v8"))
    step = lambda do |name|
      register_for_test_cleanup(Step.create!(name: name, label: name, rank: 1, docker_image_id: image.id))
    end
    clustering, normalization, marker_enrich = step.call('clustering'), step.call('normalization'), step.call('marker_enrich')
    make = lambda do |st, name, obsolete|
      register_for_test_cleanup(StdMethod.create!(name: name, label: name, step_id: st.id, docker_image_id: image.id,
                                                  obsolete: obsolete))
    end
    # As on dev and prod: SLM 369 live / 372 obsolete twin, LogNormalize seurat_log 343 live / seurat 313 obsolete
    slm_twin = make.call(clustering, 'seurat_slm', true)
    slm = make.call(clustering, 'seurat_slm', false)
    kmeans = make.call(clustering, 'kmeans', false)
    lognorm_old = make.call(normalization, 'seurat', true)
    lognorm = make.call(normalization, 'seurat_log', false)

    summary = LargeDatasetOkV8Flags.upsert!(docker_image_id: image.id)

    flagged = ->(record) { Basic.json_flag_true?(Basic.safe_parse_json(record.reload.obj_attrs_json, {})[Basic::LARGE_DATASET_OK_ATTR]) }
    [slm, slm_twin, lognorm, lognorm_old].each { |sm| assert flagged.call(sm), "#{sm.name}##{sm.id} not flagged" }
    assert_not flagged.call(kmeans)
    assert Basic.json_flag_true?(Basic.safe_parse_json(marker_enrich.reload.attrs_json, {})[Basic::LARGE_DATASET_OK_ATTR])
    assert_includes summary[:updated], "step:marker_enrich##{marker_enrich.id}"
    assert_includes summary[:updated], "std_method:seurat_slm##{slm.id}"
  end

  test 'large_dataset_ok command specs match ScaleData and FilterRows commands only' do
    scaling, filtering = LargeDatasetOkV8Flags::COMMAND_SPECS
    assert LargeDatasetOkV8Flags.send(:command_matches?, { 'program' => 'Rscript --vanilla scaling.v8.R' }, scaling)
    assert LargeDatasetOkV8Flags.send(:command_matches?, { 'program' => 'python3 scaling.v8.py' }, scaling)
    assert_not LargeDatasetOkV8Flags.send(:command_matches?, { 'program' => 'Rscript scaling.bulk.v8.R' }, scaling)
    rows = { 'program' => 'python3 /srv/filter.v8.py', 'opts' => [{ 'opt' => '-T', 'value' => 'FilterRows' }] }
    cols = { 'program' => 'python3 /srv/filter.v8.py', 'opts' => [{ 'opt' => '-T', 'value' => 'FilterCols' }] }
    assert LargeDatasetOkV8Flags.send(:command_matches?, rows, filtering)
    assert_not LargeDatasetOkV8Flags.send(:command_matches?, cols, filtering)
    assert_not LargeDatasetOkV8Flags.send(:command_matches?, { 'program' => 'Rscript filtering.R' }, filtering)
  end

  test 'large_dataset_analysis_notice describes the uploaded dataset and points to each step' do
    ENV['ASAP_LARGE_DATASET_MIN_CELLS'] = '100000'
    msg = Basic.large_dataset_analysis_notice(370_115)
    assert_match(/\AThis dataset has 370,115 cells\. From 100,000 cells/, msg)
    assert_match(/each step says which of its methods are unavailable and why/, msg)
    assert_no_match(/selected input/i, msg)
    assert_match(/cell filtering/i, msg)
  end

  test 'input_matrix_nber_cols_from_attrs_or_payload reads payload nber_cols' do
    h = {
      'input_matrix' => {
        'annot_id' => 1,
        'nber_cols' => 12345
      }
    }
    assert_equal 12_345, Basic.input_matrix_nber_cols_from_attrs_or_payload(h)
  end

  test 'annot_large_dataset? uses nber_cols when cells axis is greater than 1' do
    ENV['ASAP_LARGE_DATASET_MIN_CELLS'] = '100000'
    small = Struct.new(:nber_cols, :nber_rows).new(50_000, 20_000)
    large = Struct.new(:nber_cols, :nber_rows).new(200_000, 20_000)
    row_meta = Struct.new(:nber_cols, :nber_rows).new(1, 20_000)
    assert_not Basic.annot_large_dataset?(small)
    assert Basic.annot_large_dataset?(large)
    assert_not Basic.annot_large_dataset?(row_meta)
  end

  test 'json_flag_true? accepts boolean and string forms' do
    assert Basic.json_flag_true?(true)
    assert Basic.json_flag_true?('true')
    assert Basic.json_flag_true?('1')
    assert_not Basic.json_flag_true?(false)
    assert_not Basic.json_flag_true?('false')
    assert_not Basic.json_flag_true?(nil)
  end
end
