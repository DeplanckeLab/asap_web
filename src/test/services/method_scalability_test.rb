# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'
require 'tmpdir'

# Data of the public Method scalability page (MethodScalability) and the shared model builder (PredModelsBuilder).
class MethodScalabilityTest < ActiveSupport::TestCase
  S = MethodScalability

  def run_point(id, cells, t, m, genes: 20_000, extra: {})
    { :id => id, :t => t, :m => m, :c => 4, 'nber_cols' => cells, 'nber_rows' => genes }.merge(extra)
  end

  def bench_point(cells, t, m)
    { :id => 'benchmark', :t => t, :m => m, :c => 16, 'nber_cols' => cells, 'nber_rows' => 30_000 }
  end

  # Records of an asap_run image: steps ranked 2 (normalization) and 1 (parsing), a hidden step, live and obsolete methods.
  def create_records!
    hex = SecureRandom.hex(4)
    @image = register_for_test_cleanup(DockerImage.create!(name: "test/asap_run_scal_#{hex}", tag: 'v8',
                                                           full_name: "test/asap_run_scal_#{hex}:v8"))
    @version = register_for_test_cleanup(Version.create!(description: "scalability test #{hex}", activated: false))
    step = lambda do |name, rank, hidden = false|
      register_for_test_cleanup(Step.create!(name: "#{name}_#{hex}", label: name.capitalize, rank: rank,
                                             hidden: hidden, docker_image_id: @image.id))
    end
    @norm = step.call('normalization', 2)
    @parse = step.call('parsing', 1)
    @hidden = step.call('cell_scatter', 3, true)
    meth = lambda do |st, name, label, obsolete: false|
      register_for_test_cleanup(StdMethod.create!(name: name, label: label, step_id: st.id, docker_image_id: @image.id,
                                                  obsolete: obsolete))
    end
    @seurat = meth.call(@norm, 'seurat_log', 'LogNormalize [Seurat]')
    @scanpy = meth.call(@norm, 'scanpy', 'normalize_total + log1p [Scanpy]')
    @old = meth.call(@norm, 'seurat', 'LogNormalize (old)', obsolete: true)
    @never = meth.call(@norm, 'never_run', 'Never run')
    @parsing = meth.call(@parse, 'parsing', 'Parsing')
    @scatter = meth.call(@hidden, 'scatter', 'Scatter')
  end

  def run_stats_list
    seurat_runs = (1..600).map do |i|
      run_point(9_100_000 + i, 1_000 + (i * 97) % 50_000, 2.0 + i % 7, 1_500_000 + i, extra: { 'project_key' => "secret#{i}" })
    end
    seurat_runs << run_point(7_654_321, 400_000, 900.0, 30_000_000)
    seurat_runs += [5_000, 100_000, 1_000_000].map { |c| bench_point(c, c / 1000.0, c * 10.0) }
    [
      { std_method_id: @seurat.id, std_method_name: 'seurat_log', pred_params: nil, runs: seurat_runs },
      { std_method_id: @scanpy.id, std_method_name: 'scanpy', pred_params: nil,
        runs: [run_point(8_765_431, 3_000, 30.0, 2_000_000), run_point(8_765_432, 30_000, 120.0, nil)] },
      { std_method_id: @old.id, std_method_name: 'seurat', pred_params: nil,
        runs: [run_point(1, 3_000, 30.0, 2_000_000)] * 3 },
      { std_method_id: @parsing.id, std_method_name: 'parsing', pred_params: nil,
        runs: [2_000, 20_000, 200_000].map { |c| run_point(c, c, c / 100.0, c * 50.0) } },
      { std_method_id: @scatter.id, std_method_name: 'scatter', pred_params: nil,
        runs: [run_point(5, 3_000, 30.0, 2_000_000)] * 3 },
      { std_method_id: @never.id, std_method_name: 'never_run', pred_params: nil, runs: [] }
    ]
  end

  def with_files
    Dir.mktmpdir do |dir|
      Basic.stub(:prediction_data_root_mount, dir) do
        Basic.stub(:get_asap_docker, ->(v) { v&.id == @version.id ? @image : nil }) do
          yield dir
        end
      end
    end
  end

  test 'page data: live methods of visible steps in pipeline order, public fields only, model curves' do
    create_records!
    with_files do |dir|
      list = run_stats_list
      Basic.stub(:get_run_stats, list) do
        summary = PredModelsBuilder.json_models!(@version)
        assert_equal File.join(dir, 'run_stats', "#{@version.id}.json"), summary[:run_stats_path]
        assert_equal 3, summary[:benchmark_points]
      end

      data = S.for_version(@version)
      assert_equal %w[Parsing Normalization], data[:panels].map { |p| p[:title] }, 'pipeline order, hidden step left out'
      ids = data[:panels].flat_map { |p| p[:methods].map { |m| m[:id] } }
      assert_equal [@parsing.id, @seurat.id, @scanpy.id], ids, 'by label within a step; obsolete and hidden excluded'
      assert_equal ['Never run'], data[:panels].last[:no_data]

      # nothing that identifies a run, a project or a user
      json = data.to_json
      refute_includes json, 'secret'
      run_ids = list.flat_map { |e| e[:runs].map { |r| r[:id] } }.grep(Integer).reject { |id| id < 1_000_000 }
      numbers = []
      collect = ->(v) { v.is_a?(Hash) ? v.each_value(&collect) : v.is_a?(Array) ? v.each(&collect) : (numbers << v if v.is_a?(Numeric)) }
      collect.call(JSON.parse(json))
      assert_empty numbers & run_ids, 'no run id in the page data'
      data[:panels].flat_map { |p| p[:methods] }.each do |m|
        assert_equal %i[id label n_runs n_benchmark runs benchmark models].sort, m.keys.sort
        [m[:runs], m[:benchmark]].each { |cols| assert_equal S::POINT_FIELDS.sort, cols.keys.map(&:to_s).sort }
      end

      seurat = data[:panels].last[:methods].find { |m| m[:id] == @seurat.id }
      assert_equal 601, seurat[:n_runs]
      assert_equal 3, seurat[:n_benchmark]
      assert_equal S::MAX_RUN_POINTS, seurat[:runs][:cells].size, 'runs drawn are capped'
      assert_includes seurat[:runs][:cells], 400_000, 'the largest run is kept'
      i = seurat[:runs][:cells].index(400_000)
      assert_in_delta 15.0, seurat[:runs][:time_min][i], 1e-9, 'minutes'
      assert_in_delta 30.0, seurat[:runs][:ram_gb][i], 1e-9, 'GB = KB / 1e6 (100 GB limit = 100,000,000 KB)'
      assert_equal [16, 16, 16], seurat[:benchmark][:cores]

      curve = seurat[:models][:time_min]
      assert_equal S::CURVE_POINTS, curve[:cells].size
      assert_equal 1_000_000 * RunResourcePrediction::EXTRAPOLATION_FACTOR, curve[:cells].last
      assert curve[:values].all? { |v| v.positive? }
      assert seurat[:models].key?(:ram_gb)

      scanpy = data[:panels].last[:methods].find { |m| m[:id] == @scanpy.id }
      assert_equal [2.0, nil], scanpy[:runs][:ram_gb], 'a run without memory has none'
      assert_empty scanpy[:models], 'fewer than 3 points: no model'

      assert_equal 100.0, data[:ram_limit_gb]
      assert_equal 2880.0, data[:time_limit_min]
      assert_equal Basic.large_dataset_min_cells, data[:gate_cells]
      assert_equal File.mtime(File.join(dir, 'run_stats', "#{@version.id}.json")).iso8601, data[:data_date]

      one = S.for_method(@seurat)
      assert_equal ['LogNormalize [Seurat]'], one[:panels].map { |p| p[:title] }
      assert_equal [@seurat.id], one[:panels].first[:methods].map { |m| m[:id] }
      assert_nil S.for_method(@old), 'obsolete method: no plot'
      assert_nil S.for_method(@never), 'no point: no plot'
    end
  end

  test 'no run stats file: no panel, the steps are listed as without measurements' do
    create_records!
    with_files do
      data = S.for_version(@version)
      assert_empty data[:panels]
      assert_equal %w[Parsing Normalization], data[:empty_steps].map { |s| s[:title] }
      assert_nil data[:data_date]
    end
  end

  test 'a step with more than six methods is split into panels; methods for one project type get their own' do
    step = Step.new(id: 1, name: 'clustering', label: 'Clustering', rank: 1)
    methods = (1..9).map do |i|
      attrs = i > 7 ? { 'project_types' => ['Bulk transcriptomics'] }.to_json : '{}'
      StdMethod.new(id: i, name: "m#{i}", label: "Method #{i}", step_id: 1, obj_attrs_json: attrs)
    end
    stats = methods.to_h do |m|
      [m.id, { 'runs' => [1_000, 10_000].map { |c| { 'id' => 1, 't' => 5, 'm' => 1000, 'c' => 1, 'nber_cols' => c, 'nber_rows' => 100 } } }]
    end
    data = S.assemble(version_id: 8, steps: [step], methods: methods, run_stats: stats, models: ->(*) { nil },
                      data_date: nil, project_type_tags: { 'Bulk transcriptomics' => 'bulk' })
    assert_equal ['Clustering, 1 of 2', 'Clustering, 2 of 2', 'Clustering (bulk)'], data[:panels].map { |p| p[:title] }
    assert_equal [4, 3, 2], data[:panels].map { |p| p[:methods].size }
    assert data[:panels].all? { |p| p[:methods].size <= S::PALETTE.size }
  end

  test 'sampling keeps small size bins whole and is deterministic' do
    runs = (1..1_000).map { |i| { 'nber_cols' => 2_000, 't' => i } } + [{ 'nber_cols' => 900_000, 't' => 5 }]
    sample = S.sample_runs(runs, 50)
    assert_equal 50, sample.size
    assert_includes sample.map { |r| r['nber_cols'] }, 900_000
    small = sample.select { |r| r['nber_cols'] == 2_000 }.map { |r| r['t'] }
    assert_equal [1, 1_000], [small.min, small.max], 'shortest and longest runs of a bin kept'
    assert_equal sample, S.sample_runs(runs.shuffle(random: Random.new(1)), 50)
  end
end
