# frozen_string_literal: true

require 'test_helper'

# GET /projects/:key/get_attributes for the JackStraw step: which PCA runs the form offers, the reason given for the
# others, and the JackStraw PCs carried by the PCA options (UMAP, t-SNE and clustering default to them).
class JackstrawFormTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    hex = SecureRandom.hex(4)
    @image = register_for_test_cleanup(DockerImage.create!(name: ENV.fetch('ASAP_DOCKER_NAME'), tag: "js#{hex}",
                                                           full_name: "#{ENV.fetch('ASAP_DOCKER_NAME')}:js#{hex}"))
    env = { 'docker_images' => { 'asap_run' => { 'name' => @image.name, 'tag' => @image.tag } } }
    @version = register_for_test_cleanup(Version.create!(description: "jackstraw form #{hex}", activated: false,
                                                         env_json: env.to_json))
    Speed.first || register_for_test_cleanup(Speed.create!(name: "test #{hex}"))
    @classes = %w[dataset col_mdata numeric_mdata].map do |n|
      DataClass.find_by(name: n) || register_for_test_cleanup(DataClass.create!(name: n))
    end
    step = ->(name, rank) { Step.create!(name: name, label: name, rank: rank, version_id: @version.id, docker_image_id: @image.id) }
    @normalization, @scaling, @pca = step.call('normalization', 3), step.call('scaling', 5), step.call('pca_sc', 6)
    JackstrawV8StdMethods.upsert!(version_id: @version.id, docker_image_id: @image.id)
    @jackstraw = Step.find_by!(name: 'jackstraw', docker_image_id: @image.id)
    @jackstraw_method = StdMethod.find_by!(name: 'jackstraw', step_id: @jackstraw.id)

    @owner = register_for_test_cleanup(User.create!(email: "jsform_#{hex}@example.com", password: 'password1234'))
    @project = create_test_project!(user_id: @owner.id, version_id: @version.id)
    @output_dirs = []
  end

  teardown do
    @output_dirs.each { |d| FileUtils.rm_rf(d) }
    Annot.where(project_id: @project.id).delete_all if @project&.id
    Run.where(project_id: @project.id).delete_all if @project&.id
    StdMethod.where(docker_image_id: @image.id).delete_all
    Step.where(docker_image_id: @image.id).delete_all
  end

  def annot!(run, name, dim:, **attrs)
    Annot.create!({ project_id: @project.id, run_id: run.id, step_id: run.step_id, name: name, dim: dim,
                    filepath: 'parsing/output.loom',
                    data_class_ids: @classes.map(&:id).join(',') }.merge(attrs))
  end

  # Normalization (method norm_method), Scaling when scaled, PCA on the last layer; returns the PCA embedding annot
  def pca!(norm_method, scaled: true)
    norm_sm = StdMethod.create!(name: norm_method, label: norm_method, step_id: @normalization.id,
                                docker_image_id: @image.id, version_id: @version.id)
    run = Run.create!(project_id: @project.id, step_id: @normalization.id, std_method_id: norm_sm.id, status_id: 3)
    layer = annot!(run, "/layers/_norm_#{run.id}", dim: 3, data_class_ids: '')
    if scaled
      run = Run.create!(project_id: @project.id, step_id: @scaling.id, status_id: 3, lineage_run_ids: run.id.to_s)
      layer = annot!(run, "/layers/_scale_#{run.id}", dim: 3, data_class_ids: '')
    end
    opts = [{ 'opt' => '--input_meta', 'param_key' => 'input_matrix_dataset', 'value' => layer.name }]
    pca_run = Run.create!(project_id: @project.id, step_id: @pca.id, status_id: 3, lineage_run_ids: run.lineage_run_ids.to_s,
                          attrs_json: { 'input_matrix' => { 'run_id' => run.id, 'annot_id' => layer.id } }.to_json,
                          command_json: { 'opts' => opts }.to_json)
    annot!(pca_run, "/col_attrs/_pca_#{pca_run.id}_seurat_30D", dim: 1, nber_rows: 30, nber_cols: 2700)
  end

  test 'the form offers PCA runs on scaled data only, gives the reason for the others, and carries the JackStraw PCs' do
    ok = pca!('seurat_log')
    sct = pca!('seurat_sct', scaled: false)
    unscaled = pca!('seurat_log', scaled: false)
    js = Run.create!(project_id: @project.id, step_id: @jackstraw.id, std_method_id: @jackstraw_method.id, status_id: 3,
                     attrs_json: { 'input_matrix' => { 'run_id' => ok.run_id, 'annot_id' => ok.id } }.to_json)
    path = JackstrawV8StdMethods.output_json_path(@project, js)
    FileUtils.mkdir_p(path.dirname)
    @output_dirs << path.dirname.to_s
    File.write(path, { 'jackstraw' => { 'n_leading_significant_pcs' => 13, 'pc_pvalues' => [0.0] * 13 + [1.0] * 17 } }.to_json)

    sign_in @owner
    get get_attributes_project_path(@project.key), params: { step_id: @jackstraw.id, obj_id: @jackstraw_method.id }
    assert_response :success
    body = response.body

    values = body.scan(/value="(\{[^"]*\})"/).map { |(v)| JSON.parse(CGI.unescapeHTML(v)) }.select { |h| h['annot_id'] }
    assert_equal [ok.id], values.map { |h| h['annot_id'] }.uniq, 'only the PCA on the scaled layer is offered'
    assert_equal 13, values.first['jackstraw_nber_pcs']

    text = CGI.unescapeHTML(body.gsub(/<[^>]+>/, ' ')).squish
    assert_includes text, 'Not offered:'
    assert_includes text, "_pca_#{sct.run_id}_seurat_30D: it was computed on SCTransform data"
    assert_includes text, "_pca_#{unscaled.run_id}_seurat_30D: its input matrix is not scaled"
    # Number of PCs to test: default and maximum from the chosen PCA
    assert_includes body, '#input_matrix.nber_rows|min'
  end
end
