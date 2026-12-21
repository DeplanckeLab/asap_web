# frozen_string_literal: true

require 'test_helper'
require Rails.root.join('lib/jackstraw_v8_std_methods').to_s
require Rails.root.join('lib/clustering_v8_std_methods').to_s
require Rails.root.join('lib/tsne_umap_v8_std_methods').to_s
require Rails.root.join('lib/seurat_tsne_umap_v8_std_methods').to_s

# The JackStraw step (after PCA): its definition, the PCA runs it accepts, and the number of PCs it gives UMAP,
# t-SNE and clustering. Steps and methods live under a docker image made by the test.
class JackstrawV8StdMethodsTest < ActiveSupport::TestCase
  setup do
    hex = SecureRandom.hex(4)
    @image = register_for_test_cleanup(DockerImage.create!(name: "test/asap_run_js_#{hex}", tag: "vjs#{hex}",
                                                           full_name: "test/asap_run_js_#{hex}:v8"))
    @version = register_for_test_cleanup(Version.create!(description: "jackstraw test #{hex}", activated: false))
    Speed.first || register_for_test_cleanup(Speed.create!(name: "test #{hex}"))
    @output_dirs = []
  end

  teardown do
    @output_dirs.each { |d| FileUtils.rm_rf(d) }
    if @project&.id
      Annot.where(project_id: @project.id).delete_all
      Run.where(project_id: @project.id).delete_all
    end
    # Steps and methods of the test image (the upsert creates some of them)
    StdMethod.where(docker_image_id: @image.id).delete_all
    Step.where(docker_image_id: @image.id).delete_all
  end

  def make_step(name, rank: 1)
    Step.create!(name: name, label: name, rank: rank, version_id: @version.id, docker_image_id: @image.id)
  end

  def make_method(step, name)
    StdMethod.create!(name: name, label: name, step_id: step.id, docker_image_id: @image.id, version_id: @version.id)
  end

  def flagged_obj_attrs(record)
    Basic.safe_parse_json(record.reload.obj_attrs_json, {})
  end

  # Project with a normalization run (LogNormalize or SCTransform), a scaling run, and a PCA run on the scaled layer
  # (or on the normalized layer when scaled: false). Returns the PCA run and its embedding annot.
  def build_pipeline(norm_method: 'seurat_log', scaled: true, features: '/row_attrs/_hvg_1_vst', with_command: true)
    @steps ||= {
      'normalization' => make_step('normalization', rank: 3), 'scaling' => make_step('scaling', rank: 5),
      'pca_sc' => make_step('pca_sc', rank: 6), 'jackstraw' => make_step('jackstraw', rank: 7)
    }
    @user ||= register_for_test_cleanup(User.create!(email: "js_#{SecureRandom.hex(4)}@example.com",
                                                     password: 'password1234'))
    @project ||= create_test_project!(user_id: @user.id)
    norm_sm = make_method(@steps['normalization'], norm_method)
    norm_run = Run.create!(project_id: @project.id, step_id: @steps['normalization'].id, std_method_id: norm_sm.id,
                           status_id: 3, lineage_run_ids: '')
    norm_layer = Annot.create!(project_id: @project.id, run_id: norm_run.id, step_id: @steps['normalization'].id,
                               name: "/layers/_norm_#{norm_run.id}_#{norm_method}", filepath: 'parsing/output.loom', dim: 3)
    input_run, input_layer = norm_run, norm_layer
    if scaled
      input_run = Run.create!(project_id: @project.id, step_id: @steps['scaling'].id, status_id: 3,
                              lineage_run_ids: norm_run.id.to_s)
      input_layer = Annot.create!(project_id: @project.id, run_id: input_run.id, step_id: @steps['scaling'].id,
                                  name: "/layers/_scale_#{input_run.id}_seurat", filepath: 'parsing/output.loom', dim: 3)
    end
    opts = [{ 'opt' => '-f', 'param_key' => 'input_matrix_filename', 'value' => '/data/x/parsing/output.loom' },
            { 'opt' => '--input_meta', 'param_key' => 'input_matrix_dataset', 'value' => input_layer.name }]
    opts << { 'opt' => '--features', 'param_key' => 'variable_features_dataset', 'value' => features } if features
    attrs = { 'input_matrix' => { 'run_id' => input_run.id, 'annot_id' => input_layer.id,
                                  'output_dataset' => input_layer.name }.to_json }
    pca_run = Run.create!(project_id: @project.id, step_id: @steps['pca_sc'].id, status_id: 3,
                          lineage_run_ids: [norm_run.id, (input_run.id if scaled)].compact.join(','),
                          attrs_json: attrs.to_json, command_json: with_command ? { 'opts' => opts }.to_json : '{}')
    pca_annot = Annot.create!(project_id: @project.id, run_id: pca_run.id, step_id: @steps['pca_sc'].id,
                              name: "/col_attrs/_pca_#{pca_run.id}_seurat_50D", filepath: 'parsing/output.loom',
                              dim: 1, nber_rows: 50, nber_cols: 3000)
    [pca_run, pca_annot]
  end

  # A JackStraw run on pca_annot, with its output.json written where the run page reads it
  def jackstraw_run!(pca_annot, status_id: 3, leading: 24, p: nil)
    run = Run.create!(project_id: @project.id, step_id: @steps['jackstraw'].id, status_id: status_id,
                      attrs_json: { 'input_matrix' => { 'run_id' => pca_annot.run_id, 'annot_id' => pca_annot.id }.to_json }.to_json)
    path = JackstrawV8StdMethods.output_json_path(@project, run)
    FileUtils.mkdir_p(path.dirname)
    @output_dirs << path.dirname.to_s
    js = { 'n_pcs' => 50, 'pc_pvalues' => p || (Array.new(leading, 0.0) + Array.new(50 - leading, 1.0)) }
    js['n_leading_significant_pcs'] = leading if leading
    File.write(path, { 'parameters' => { 'pc_thresh' => 0.05 }, 'jackstraw' => js }.to_json)
    run
  end

  test 'upsert creates the step right after PCA, moving the next steps down, and is idempotent' do
    normalization = make_step('normalization', rank: 3)
    pca = make_step('pca_sc', rank: 6)
    umap = make_step('umap', rank: 7)
    clustering = make_step('clustering', rank: 7)
    summary = JackstrawV8StdMethods.upsert!(version_id: @version.id, docker_image_id: @image.id)

    step = Step.find_by!(name: 'jackstraw', docker_image_id: @image.id)
    assert_equal 7, step.rank
    assert_equal [3, 6, 8, 8], [normalization, pca, umap, clustering].map { |s| s.reload.rank }
    assert_equal 2, summary[:ranks_shifted].size
    assert_equal 'JackStraw', step.label
    assert_equal ProjectType::SC_LIKE_TAGS, JSON.parse(step.attrs_json)['project_types']
    assert_match(/100 to 150 for an atlas/, step.description)

    sm = StdMethod.find_by!(name: 'jackstraw', step_id: step.id)
    assert_includes summary[:created], 'std_method:jackstraw'
    cmd = JSON.parse(sm.command_json)
    assert_equal 'python3.12 -u jackstraw.v8.py', cmd['program']
    assert_equal %w[nber_cols nber_rows std_method_name], cmd['predict_params']
    by_opt = cmd['opts'].index_by { |o| o['opt'] }
    assert_equal 'pca_input_matrix_dataset', by_opt['--input_meta']['param_key']
    assert_equal true, by_opt['--features']['omit_when_null']
    assert_equal '/row_attrs/_jackstraw_#{run_num}_#{std_method_name}', by_opt['--output_meta']['value']
    assert_equal '/attrs/_jackstraw_#{run_num}_#{std_method_name}_pc', by_opt['--output_pc_meta']['value']
    assert_equal '/attrs/_jackstraw_#{run_num}_#{std_method_name}_qq', by_opt['--output_qq_meta']['value']
    %w[-loom --n_pcs --num_replicate --prop_freq --score_thresh --pc_thresh --seed -o].each { |o| assert by_opt[o], o }

    # The three datasets the script writes are registered as annots of the run (deleting it then cleans the Loom)
    outputs = JSON.parse(step.output_json)['expected_outputs']
    assert_equal '#{output_matrix_dataset}', outputs['output_matrix']['dataset']
    assert_equal '#{output_pc_dataset}', outputs['output_pc_table']['dataset']
    assert_equal '#{output_qq_dataset}', outputs['output_qq_table']['dataset']
    assert(outputs.values_at('output_matrix', 'output_pc_table', 'output_qq_table').all? { |o| o['filepath'] == '#{input_matrix_filename}' })

    attrs = JSON.parse(step.method_attrs_json)
    assert_equal %w[pca_sc], attrs['input_matrix']['source_steps']
    assert_equal '#input_matrix.nber_rows|min', attrs['nber_pcs']['default_expression']
    assert_equal({ 'num_replicate' => 100, 'prop_freq' => 0.01, 'score_thresh' => 1e-05, 'pc_thresh' => 0.05, 'seed' => 42 },
                 %w[num_replicate prop_freq score_thresh pc_thresh seed].to_h { |k| [k, attrs[k]['default']] })
    assert(%w[num_replicate prop_freq score_thresh pc_thresh seed].all? { |k| attrs[k]['advanced'] })

    again = JackstrawV8StdMethods.upsert!(version_id: @version.id, docker_image_id: @image.id)
    assert_empty again[:created]
    assert_empty again[:updated]
    assert_empty again[:ranks_shifted]
    assert_equal 7, step.reload.rank
  end

  test 'upsert keeps the large_dataset_ok flag the flags task sets' do
    make_step('pca_sc', rank: 6)
    JackstrawV8StdMethods.upsert!(version_id: @version.id, docker_image_id: @image.id)
    LargeDatasetOkV8Flags.upsert!(docker_image_id: @image.id)
    sm = StdMethod.find_by!(name: 'jackstraw', docker_image_id: @image.id)
    assert Basic.json_flag_true?(flagged_obj_attrs(sm)[Basic::LARGE_DATASET_OK_ATTR])

    summary = JackstrawV8StdMethods.upsert!(version_id: @version.id, docker_image_id: @image.id)
    assert Basic.json_flag_true?(flagged_obj_attrs(sm)[Basic::LARGE_DATASET_OK_ATTR]), 'flag lost on re-upsert'
    assert_includes summary[:unchanged], "std_method:jackstraw##{sm.id}"
  end

  test 'the PCA inputs come from its command line: scaled layer and variable genes' do
    pca_run, = build_pipeline
    inputs = JackstrawV8StdMethods.pca_run_inputs(pca_run)
    assert_match(%r{\A/layers/_scale_\d+_seurat\z}, inputs[:input_dataset])
    assert_equal '/row_attrs/_hvg_1_vst', inputs[:features_dataset]
    assert_nil JackstrawV8StdMethods.pca_unavailable_reason(pca_run)

    all_genes, = build_pipeline(features: nil)
    assert_nil JackstrawV8StdMethods.pca_run_inputs(all_genes)[:features_dataset], '--features left out: all genes'

    # A run without a command line falls back to its form values
    no_cmd, = build_pipeline(with_command: false)
    assert_match(%r{\A/layers/_scale_}, JackstrawV8StdMethods.pca_run_inputs(no_cmd)[:input_dataset])
  end

  test 'PCA runs on SCTransform data or on an unscaled matrix are refused, with the reason' do
    sct, = build_pipeline(norm_method: 'seurat_sct', scaled: false, features: nil)
    assert_match(/SCTransform/, JackstrawV8StdMethods.pca_unavailable_reason(sct))
    sct_scaled, = build_pipeline(norm_method: 'seurat_sct', scaled: true)
    assert_match(/SCTransform/, JackstrawV8StdMethods.pca_unavailable_reason(sct_scaled))
    unscaled, = build_pipeline(scaled: false)
    assert_match(/not scaled/, JackstrawV8StdMethods.pca_unavailable_reason(unscaled))
    assert_match(/imported/, JackstrawV8StdMethods.pca_unavailable_reason(nil))
  end

  test 'the form offers the eligible PCA outputs and lists the others with their reason' do
    _, ok_annot = build_pipeline
    _, sct_annot = build_pipeline(norm_method: 'seurat_sct', scaled: false)
    imported = Annot.create!(project_id: @project.id, name: '/col_attrs/X_pca', filepath: 'parsing/output.loom',
                             dim: 1, imported: true)
    offered, excluded = JackstrawV8StdMethods.partition_pca_annots([ok_annot, sct_annot, imported])
    assert_equal [ok_annot.id], offered.map(&:id)
    assert_equal [sct_annot.id, imported.id], excluded.map { |a, _| a.id }
    assert_match(/SCTransform/, excluded.first.last)
    assert_match(/imported/, excluded.last.last)
  end

  test 'set_run gives the script the PCA inputs, and fails a refused PCA with the reason' do
    pca_run, = build_pipeline
    h_var = {}
    h_res = {}
    Basic.send(:apply_jackstraw_pca_inputs!, h_var, h_res, pca_run)
    assert_nil h_res[:error]
    assert_match(%r{\A/layers/_scale_}, h_var['pca_input_matrix_dataset'])
    assert_equal '/row_attrs/_hvg_1_vst', h_var['pca_variable_features_dataset']

    sct, = build_pipeline(norm_method: 'seurat_sct', scaled: false)
    h_var = {}
    Basic.send(:apply_jackstraw_pca_inputs!, h_var, h_res, sct)
    assert_match(/\AJackStraw cannot run on this PCA: .*SCTransform/, h_res[:error])
    assert_nil h_var['pca_input_matrix_dataset']
  end

  test 'downstream PCs: leading significant PCs of the latest successful JackStraw run, at most the PCA PCs' do
    _, annot = build_pipeline
    _, other = build_pipeline
    assert_equal({}, JackstrawV8StdMethods.leading_pcs_by_pca_annot(@project, [annot, other]))

    jackstraw_run!(annot, leading: 24)
    assert_equal({ annot.id => 24 }, JackstrawV8StdMethods.leading_pcs_by_pca_annot(@project, [annot, other]))
    jackstraw_run!(annot, leading: 31)                    # latest run wins
    jackstraw_run!(annot, leading: 12, status_id: 4)      # failed runs do not count
    assert_equal({ annot.id => 31 }, JackstrawV8StdMethods.leading_pcs_by_pca_annot(@project, [annot]))

    annot.update_columns(nber_rows: 20)                   # bounded by the PCs the PCA computed
    assert_equal({ annot.id => 20 }, JackstrawV8StdMethods.leading_pcs_by_pca_annot(@project, [annot.reload]))

    jackstraw_run!(other, leading: 1)                     # fewer than 2: the forms keep their usual default
    assert_equal({}, JackstrawV8StdMethods.leading_pcs_by_pca_annot(@project, [other]))
    # An output.json without n_leading_significant_pcs: PCs before the first one with p >= pc_thresh
    jackstraw_run!(other, leading: nil, p: [0.0, 1e-9, 0.01, 0.2, 0.001] + Array.new(45, 1.0))
    assert_equal({ other.id => 3 }, JackstrawV8StdMethods.leading_pcs_by_pca_annot(@project, [other]))
  end

  test 'UMAP, t-SNE and clustering default their number of PCs to the JackStraw result, else 50' do
    expr = JackstrawV8StdMethods::DOWNSTREAM_NBER_PCS_DEFAULT_EXPRESSION
    assert_equal 'min(#input_matrix.jackstraw_nber_pcs|min?50, #input_matrix.nber_rows|min)', expr
    attrs = [
      ClusteringV8StdMethods::SEURAT_NBER_DIMS_ATTR, ClusteringV8StdMethods::SCANPY_NBER_DIMS_ATTR,
      TsneUmapV8StdMethods::SHARED_PCA_DIMS_ATTR['nber_pcs'], SeuratTsneUmapV8StdMethods::NBER_PCS_ATTR['nber_pcs']
    ]
    attrs.each do |a|
      assert_equal expr, a['default_expression']
      # Only the default changes: same bounds as before
      assert_equal 'min(#input_matrix.nber_rows|min, 200)', a['max_val_expression']
      assert_equal [2, 200], [a['min_val'], a['max_val']]
      assert_match(/JackStraw/, a['description'])
    end
  end
end
