# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'

class AnalysisJsonBuilderTest < ActiveSupport::TestCase
  test 'builds scFAIR analysis_json document from successful loom runs' do
    user = register_for_test_cleanup(User.create!(email: "ajb_#{SecureRandom.hex(4)}@example.com", password: 'password1234'))
    project = create_test_project!(user_id: user.id, input_filename: 'input_file.h5ad')
    success = Status.find_by(name: 'success')
    assert success, 'statuses.success fixture/row is required'

    docker_image = DockerImage.order(:id).first
    if docker_image
      tools = Basic.safe_parse_json(docker_image.tools_json, {})
      docker_image.update_columns(tools_json: tools.merge('java' => '17.0.19').to_json)
      docker_image.reload
    end
    step = register_for_test_cleanup(
      Step.create!(
        name: 'parsing',
        label: 'Parsing',
        rank: 1,
        docker_image_id: docker_image&.id
      )
    )

    std = register_for_test_cleanup(
      StdMethod.create!(
        name: "parsing_aj_#{SecureRandom.hex(4)}",
        label: 'Parsing',
        step_id: step.id,
        docker_image_id: docker_image&.id,
        command_json: { 'program' => 'java -jar ASAP.jar' }.to_json,
        description: 'Parse input into loom'
      )
    )

    digest = 'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
    docker_build = nil
    if docker_image
      docker_build = register_for_test_cleanup(
        DockerBuild.create!(
          docker_image_id: docker_image.id,
          tag: docker_image.tag.to_s,
          digest: digest
        )
      )
    end

    run = register_for_test_cleanup(
      Run.create!(
        project_id: project.id,
        step_id: step.id,
        std_method_id: std.id,
        status_id: success.id,
        user_id: user.id,
        start_time: Time.utc(2026, 1, 2, 3, 4, 5),
        duration: 12.5,
        nber_cores: 4,
        max_ram: 2048.0,
        docker_build_id: docker_build&.id,
        command_json: {
          'program' => 'java -jar ASAP.jar',
          'opts' => [
            { 'opt' => '-T', 'param_key' => 'tool', 'value' => 'Parsing' },
            { 'opt' => '-loom', 'param_key' => 'loom_filename', 'value' => 'parsing/output.loom' }
          ],
          'args' => []
        }.to_json,
        attrs_json: { 'nber_cols' => '100', 'seed' => '42' }.to_json,
        output_json: {
          'output_matrix' => {
            'parsing/output.loom:/matrix' => {
              'onum' => 1,
              'filename' => 'output.loom',
              'dataset' => '/matrix'
            }
          }
        }.to_json,
        lineage_run_ids: ''
      )
    )

    register_for_test_cleanup(
      Annot.create!(
        project_id: project.id,
        run_id: run.id,
        store_run_id: run.id,
        ori_run_id: run.id,
        step_id: step.id,
        filepath: 'parsing/output.loom',
        name: '/matrix',
        dim: 3,
        data_type_id: DataType.find_by(name: 'NUMERIC')&.id || 1,
        user_id: user.id,
        latest_version: true,
        version_nber: 1
      )
    )

    doc = AnalysisJsonBuilder.call(project: project, loom_filepath: 'parsing/output.loom')

    assert_equal AnalysisJsonBuilder::SCHEMA_VERSION, doc['schema_version']
    assert_equal 'ASAP', doc['pipeline_name']
    assert_kind_of Array, doc['steps']
    assert_equal 1, doc['steps'].size

    step_doc = doc['steps'].first
    assert_equal "Parsing [#{run.id}]", step_doc['step_label']
    assert_equal 'Parsing', step_doc['step_category']
    assert_includes step_doc['command'], 'java -jar ASAP.jar'
    assert_equal 42, step_doc['random_seed']
    assert_equal 4, step_doc['resources']['cpu']
    assert_in_delta 2.0, step_doc['resources']['memory_gb'], 0.0001
    assert_equal 'Java', step_doc['programming_language']
    assert_equal '17.0.19', step_doc['programming_language_version']
    assert_equal digest, step_doc['docker_image_digest']
    assert step_doc['parameters'].any? { |p| p['name'] == 'tool' && p['value'] == 'Parsing' }
    assert step_doc['outputs'].any? { |o| o['location'] == 'X' && o['type'] == 'metadata_key' }
    assert step_doc['inputs'].any? { |i| i['label'] == 'input_filename' && i['location'] == 'input_file.h5ad' }
  end

  test 'adds integration source looms as parsing inputs' do
    user = register_for_test_cleanup(User.create!(email: "ajb4_#{SecureRandom.hex(4)}@example.com", password: 'password1234'))
    source_a = create_test_project!(user_id: user.id, key: "sa#{SecureRandom.hex(3)}")
    source_b = create_test_project!(user_id: user.id, key: "sb#{SecureRandom.hex(3)}")
    project = create_test_project!(user_id: user.id)
    success = Status.find_by(name: 'success')
    assert success

    docker_image = DockerImage.order(:id).first
    step = register_for_test_cleanup(
      Step.create!(
        name: 'parsing',
        label: 'Parsing',
        rank: 1,
        docker_image_id: docker_image&.id
      )
    )
    std = register_for_test_cleanup(
      StdMethod.create!(
        name: "integration_aj_#{SecureRandom.hex(4)}",
        label: 'Integration',
        step_id: step.id,
        docker_image_id: docker_image&.id,
        command_json: { 'program' => 'rails integrate' }.to_json
      )
    )

    run = register_for_test_cleanup(
      Run.create!(
        project_id: project.id,
        step_id: step.id,
        std_method_id: std.id,
        status_id: success.id,
        user_id: user.id,
        command_json: {
          'program' => "rails integrate[#{project.key}]",
          'opts' => [],
          'args' => []
        }.to_json,
        attrs_json: {
          'integrate_method' => 'harmony',
          'integrate_source_keys' => [source_a.key, source_b.key]
        }.to_json,
        output_json: {
          'output_matrix' => {
            'parsing/output.loom:/matrix' => {
              'onum' => 1,
              'filename' => 'output.loom',
              'dataset' => '/matrix'
            }
          }
        }.to_json,
        lineage_run_ids: ''
      )
    )
    register_for_test_cleanup(
      Annot.create!(
        project_id: project.id,
        run_id: run.id,
        store_run_id: run.id,
        ori_run_id: run.id,
        step_id: step.id,
        filepath: 'parsing/output.loom',
        name: '/matrix',
        dim: 3,
        data_type_id: DataType.find_by(name: 'NUMERIC')&.id || 1,
        user_id: user.id,
        latest_version: true,
        version_nber: 1
      )
    )

    doc = AnalysisJsonBuilder.call(project: project, loom_filepath: 'parsing/output.loom')
    step_doc = doc['steps'].first
    assert step_doc

    data_root = ENV.fetch('USER_DATA_DIR')
    expected_a = "#{data_root}/#{user.id}/#{source_a.key}/parsing/output.loom"
    expected_b = "#{data_root}/#{user.id}/#{source_b.key}/parsing/output.loom"
    assert step_doc['inputs'].any? { |i| i['label'] == "integrate_source:#{source_a.key}" && i['location'] == expected_a }
    assert step_doc['inputs'].any? { |i| i['label'] == "integrate_source:#{source_b.key}" && i['location'] == expected_b }
  end

  test 'returns empty steps when loom has no annot-linked runs' do
    user = register_for_test_cleanup(User.create!(email: "ajb2_#{SecureRandom.hex(4)}@example.com", password: 'password1234'))
    project = create_test_project!(user_id: user.id)
    doc = AnalysisJsonBuilder.call(project: project, loom_filepath: 'parsing/output.loom')
    assert_equal [], doc['steps']
  end

  test 'relativizes absolute paths from another data root to project-relative paths' do
    user = register_for_test_cleanup(User.create!(email: "ajb3_#{SecureRandom.hex(4)}@example.com", password: 'password1234'))
    project = create_test_project!(user_id: user.id)
    success = Status.find_by(name: 'success')
    assert success

    docker_image = DockerImage.order(:id).first
    step = register_for_test_cleanup(
      Step.create!(
        name: 'normalization',
        label: 'Normalization',
        rank: 11,
        docker_image_id: docker_image&.id
      )
    )
    std = register_for_test_cleanup(
      StdMethod.create!(
        name: "norm_aj_#{SecureRandom.hex(4)}",
        label: 'Normalization',
        step_id: step.id,
        docker_image_id: docker_image&.id,
        command_json: { 'program' => 'Rscript norm.R' }.to_json
      )
    )

    foreign_loom = "/data/asap/users/#{user.id}/#{project.key}/parsing/output.loom"
    foreign_outdir = "/data/asap/users/#{user.id}/#{project.key}/normalization/12"
    run = register_for_test_cleanup(
      Run.create!(
        project_id: project.id,
        step_id: step.id,
        std_method_id: std.id,
        status_id: success.id,
        user_id: user.id,
        command_json: {
          'program' => 'Rscript norm.R',
          'opts' => [
            { 'opt' => '-f', 'param_key' => 'input_matrix_filename', 'value' => foreign_loom },
            { 'opt' => '-o', 'param_key' => 'output_dir', 'value' => foreign_outdir }
          ],
          'args' => []
        }.to_json,
        attrs_json: { 'input_matrix_filename' => foreign_loom }.to_json,
        output_json: {
          'output_json' => {
            "#{foreign_outdir}/output.json" => { 'onum' => 1, 'filename' => 'output.json' }
          }
        }.to_json,
        lineage_run_ids: ''
      )
    )
    register_for_test_cleanup(
      Annot.create!(
        project_id: project.id,
        run_id: run.id,
        store_run_id: run.id,
        filepath: 'parsing/output.loom',
        name: '/layers/norm',
        dim: 3,
        data_type_id: DataType.find_by(name: 'NUMERIC')&.id || 1,
        user_id: user.id,
        latest_version: true,
        version_nber: 1
      )
    )

    doc = AnalysisJsonBuilder.call(project: project, loom_filepath: 'parsing/output.loom')
    step_doc = doc['steps'].first
    assert step_doc

    json = JSON.generate(doc)
    refute_match(/\.\.\//, json)
    assert_includes step_doc['command'], 'parsing/output.loom'
    refute_includes step_doc['command'], '/data/asap/'
    assert step_doc['inputs'].any? { |i| i['location'] == 'parsing/output.loom' }
    assert step_doc['outputs'].any? { |o| o['location'] == 'normalization/12/output.json' }
    assert step_doc['parameters'].any? { |p| p['name'] == 'input_matrix_filename' && p['value'] == 'parsing/output.loom' }
  end

  test 'memory_gb reads max_ram as megabytes, also for a run from before the unit change' do
    user = register_for_test_cleanup(User.create!(email: "ajb5_#{SecureRandom.hex(4)}@example.com", password: 'password1234'))
    project = create_test_project!(user_id: user.id)
    success = Status.find_by(name: 'success')
    assert success

    docker_image = DockerImage.order(:id).first
    step = register_for_test_cleanup(
      Step.create!(
        name: 'normalization',
        label: 'Normalization',
        rank: 11,
        docker_image_id: docker_image&.id
      )
    )
    std = register_for_test_cleanup(
      StdMethod.create!(
        name: "norm_ram_#{SecureRandom.hex(4)}",
        label: 'Normalization',
        step_id: step.id,
        docker_image_id: docker_image&.id,
        command_json: { 'program' => 'Rscript norm.R' }.to_json
      )
    )

    # 1.3223 GB: GNU time %M wrote 1,386,572 KB for this 2021 run, converted to MB in the database (D5).
    run = register_for_test_cleanup(
      Run.create!(
        project_id: project.id,
        step_id: step.id,
        std_method_id: std.id,
        status_id: success.id,
        user_id: user.id,
        max_ram: 1_386_572.0 / 1024,
        command_json: { 'program' => 'Rscript norm.R', 'opts' => [], 'args' => [] }.to_json,
        attrs_json: {}.to_json,
        output_json: {
          'output_json' => {
            'normalization/1/output.json' => { 'onum' => 1, 'filename' => 'output.json' }
          }
        }.to_json,
        lineage_run_ids: ''
      )
    )
    run.update_columns(created_at: Time.utc(2021, 6, 11, 14, 7, 43))
    run.reload
    register_for_test_cleanup(
      Annot.create!(
        project_id: project.id,
        run_id: run.id,
        store_run_id: run.id,
        filepath: 'parsing/output.loom',
        name: '/layers/norm',
        dim: 3,
        data_type_id: DataType.find_by(name: 'NUMERIC')&.id || 1,
        user_id: user.id,
        latest_version: true,
        version_nber: 1
      )
    )

    doc = AnalysisJsonBuilder.call(project: project, loom_filepath: 'parsing/output.loom')
    step_doc = doc['steps'].first
    assert step_doc
    assert_in_delta 1.3223, step_doc['resources']['memory_gb'], 0.0001
  end
  # schema_analysis_json.md pipeline_version "SHOULD follow Semantic Versioning": no number is invented.
  test 'pipeline_version keeps a Semantic Version of asap_run and ASAP tags otherwise' do
    assert_equal '8.1.0', AnalysisJsonBuilder.pipeline_version_for('tag' => 'v8.1.0')
    assert_equal '8.1.0', AnalysisJsonBuilder.pipeline_version_for('version' => '8.1.0')
    assert_equal 'v8', AnalysisJsonBuilder.pipeline_version_for('tag' => 'v8')
    assert_equal 'v8', AnalysisJsonBuilder.pipeline_version_for('version' => 8)
    assert_nil AnalysisJsonBuilder.pipeline_version_for({})
    assert_nil AnalysisJsonBuilder.pipeline_version_for(nil)
  end

  # Which analysis_json recommendations an ASAP export misses (no database rows: the run is a stub).
  test 'an exported step passes the analysis_json MUST rules; its warnings are data ASAP lacks' do
    project = Struct.new(:user_id, :key, :version_id, :organism_id, :input_filename, :group_filename,
                         :parsing_attrs_json, keyword_init: true).new(user_id: 1, key: 'stubproj')
    step = Struct.new(:name, :label, :description, :docker_image).new('clustering', 'Clustering', nil, nil)
    std_method = Struct.new(:name, :label, :description, :command_program, :docker_image)
                       .new('louvain', 'Louvain', 'Louvain clustering', nil, nil)
    run = Struct.new(:id, :step, :std_method, :command_json, :attrs_json, :output_json, :docker_build, :start_time,
                     :duration, :nber_cores, :max_ram_gb, keyword_init: true).new(
      id: 12, step: step, std_method: std_method, docker_build: nil,
      command_json: { 'program' => 'Rscript clustering.R',
                      'opts' => [{ 'opt' => '-k', 'param_key' => 'k', 'value' => '10' },
                                 { 'opt' => '-f', 'param_key' => 'loom_filename', 'value' => 'parsing/output.loom' }] }.to_json,
      attrs_json: { 'seed' => '42' }.to_json,
      output_json: { 'clusters' => { 'parsing/output.loom:/col_attrs/cluster' => {} } }.to_json,
      start_time: Time.utc(2026, 1, 2, 3, 4, 5), duration: 3.0, nber_cores: 2, max_ram_gb: 1.5
    )
    h_env = { 'docker_images' => { 'asap_run' => { 'name' => 'fabdavid/asap_run', 'tag' => 'v8' } } }
    builder = AnalysisJsonBuilder.new(project: project, loom_filepath: 'parsing/output.loom', anndata_mapping: {})
    step_doc = DockerImage.stub(:find_by, nil) { builder.send(:build_step, run, h_env) }
    assert_equal ["obs['cluster']"], step_doc['outputs'].map { |output| output['location'] }
    doc = {
      'schema_version' => AnalysisJsonBuilder::SCHEMA_VERSION,
      'pipeline_name' => 'ASAP',
      'pipeline_version' => AnalysisJsonBuilder.pipeline_version_for(h_env['docker_images']['asap_run']),
      'steps' => [step_doc]
    }

    result = Scfair::AnalysisPipelineValidator.new(JSON.generate(doc)).call

    assert_empty result[:errors]
    assert_equal ['analysis_pipeline pipeline_version SHOULD follow Semantic Versioning, e.g. "5.0.0" (found "v8"); ' \
                  'it SHOULD be null if the pipeline is not versioned',
                  'docker_image_digest is RECOMMENDED when docker_image_name is not null: missing in steps[0]'],
                 result[:warnings]
  end

  # Maintainer decision 12: metadata_key locations are the AnnData accessors of ASAP's H5AD export
  # (asap_run anndata_mapping_loom_export.py), not Loom paths.
  test 'anndata_accessor maps Loom paths as the H5AD export stores them' do
    default = {}
    assert_equal 'X', AnalysisJsonBuilder.anndata_accessor('/matrix', default)
    assert_equal "layers['norm_5']", AnalysisJsonBuilder.anndata_accessor('/layers/norm_5', default)
    assert_equal "obs['leiden']", AnalysisJsonBuilder.anndata_accessor('/col_attrs/leiden', default)
    assert_equal 'obs_names', AnalysisJsonBuilder.anndata_accessor('/col_attrs/CellID', default)
    assert_equal 'var_names', AnalysisJsonBuilder.anndata_accessor('/row_attrs/Accession', default)
    assert_equal "var['_Sum']", AnalysisJsonBuilder.anndata_accessor('/row_attrs/_Sum', default)
    assert_equal "uns['analysis_pipeline']", AnalysisJsonBuilder.anndata_accessor('/attrs/analysis_pipeline', default)
    assert_equal "uns['spatial']['lib1']['images']", AnalysisJsonBuilder.anndata_accessor('/attrs/spatial/lib1/images', default)
    assert_equal "obsm['X_umap']", AnalysisJsonBuilder.anndata_accessor('/obsm/X_umap', default)
    assert_nil AnalysisJsonBuilder.anndata_accessor('/other/x', default)

    # Case A (anndata_mapping_defaults.json): counts in /matrix are raw.X, the normalized layer X is X.
    case_a = { 'x_path' => '/layers/X', 'raw_x_path' => '/matrix', 'obs_index_key' => 'barcode', 'var_index_key' => 'gene_id',
               'layers' => { 'X' => '/layers/X', 'spliced' => '/layers/spliced_7' },
               'obsm' => { '_umap_4_umap_2D' => '/col_attrs/_umap_4_umap_2D', 'spatial' => '/col_attrs/spatial' },
               'varm' => { 'loadings' => '/row_attrs/_pca_3_loadings' } }
    assert_equal 'raw.X', AnalysisJsonBuilder.anndata_accessor('/matrix', case_a)
    assert_equal 'X', AnalysisJsonBuilder.anndata_accessor('/layers/X', case_a)
    assert_equal "layers['spliced']", AnalysisJsonBuilder.anndata_accessor('/layers/spliced_7', case_a)
    assert_equal "obsm['_umap_4_umap_2D']", AnalysisJsonBuilder.anndata_accessor('/col_attrs/_umap_4_umap_2D', case_a)
    assert_equal "obsm['spatial']", AnalysisJsonBuilder.anndata_accessor('/col_attrs/spatial', case_a)
    assert_equal "varm['loadings']", AnalysisJsonBuilder.anndata_accessor('/row_attrs/_pca_3_loadings', case_a)
    assert_equal 'obs_names', AnalysisJsonBuilder.anndata_accessor('/col_attrs/barcode', case_a)
    assert_equal "obs['CellID']", AnalysisJsonBuilder.anndata_accessor('/col_attrs/CellID', case_a)
    assert_equal 'var_names', AnalysisJsonBuilder.anndata_accessor('/row_attrs/gene_id', case_a)
  end

  test 'a typical project builds analysis_json whose metadata_key locations raise no accessor warning' do
    project = Struct.new(:id, :user_id, :key, :version, :version_id, :organism_id, :input_filename, :group_filename,
                         :parsing_attrs_json, keyword_init: true).new(id: 1, user_id: 1, key: 'typical', version_id: 8)
    image = Struct.new(:name, :tag, :full_name, :digest, :tools_json).new(
      'fabdavid/asap_run', 'v8', 'fabdavid/asap_run:v8', "sha256:#{'a' * 64}", { 'python3' => '3.12.3', 'r' => '4.4.1' }.to_json
    )
    step_struct = Struct.new(:name, :label, :description, :docker_image)
    method_struct = Struct.new(:name, :label, :description, :command_program, :docker_image)
    run_struct = Struct.new(:id, :step, :std_method, :command_json, :attrs_json, :output_json, :docker_build, :start_time,
                            :duration, :nber_cores, :max_ram_gb, keyword_init: true)
    loom = 'parsing/output.loom'
    run = lambda do |id, step, method, program, inputs, outputs|
      run_struct.new(
        id: id, step: step_struct.new(step, step.capitalize, nil, image), std_method: method_struct.new(method, method, nil, nil, image),
        command_json: { 'program' => program,
                        'opts' => [{ 'opt' => '-f', 'param_key' => 'loom_filename', 'value' => loom }] +
                                  inputs.map { |key, path| { 'opt' => "--#{key}", 'param_key' => key, 'value' => path } } }.to_json,
        attrs_json: { 'seed' => '42' }.to_json,
        output_json: outputs.transform_values { |path| { "#{loom}:#{path}" => {} } }.to_json,
        docker_build: nil, start_time: Time.utc(2026, 1, 2, 3, id, 0), duration: 1.0, nber_cores: 1, max_ram_gb: 1.0
      )
    end
    runs = [
      run.call(1, 'normalization', 'seurat', 'Rscript normalization.R', { 'input_matrix' => '/matrix' }, { 'normalized' => '/layers/norm_1' }),
      run.call(2, 'hvg', 'vst', 'Rscript hvg.R', { 'input_matrix' => '/layers/norm_1' }, { 'hvg' => '/row_attrs/_hvg_2_vst' }),
      run.call(3, 'dim_reduction', 'pca', 'python3 dim_reduction.py', { 'input_matrix' => '/layers/norm_1' },
               { 'pca' => '/col_attrs/_pca_3_pca_50D' }),
      run.call(4, 'dim_reduction', 'umap', 'python3 dim_reduction.py', { 'input_dr' => '/col_attrs/_pca_3_pca_50D' },
               { 'umap' => '/col_attrs/_umap_4_umap_2D' }),
      run.call(5, 'clustering', 'leiden', 'python3 clustering.py', { 'input_dr' => '/col_attrs/_pca_3_pca_50D' },
               { 'clusters' => '/col_attrs/_clust_5_leiden' }),
      run.call(6, 'de', 'wilcoxon', 'Rscript de.R', { 'input_matrix' => '/layers/norm_1', 'groups' => '/col_attrs/_clust_5_leiden' },
               { 'de' => '/row_attrs/_de_6_wilcoxon' })
    ]
    mapping = { 'x_path' => '/matrix', 'obs_index_key' => 'CellID', 'var_index_key' => 'Accession',
                'layers' => { 'norm_1' => '/layers/norm_1' },
                'obsm' => { '_pca_3_pca_50D' => '/col_attrs/_pca_3_pca_50D', '_umap_4_umap_2D' => '/col_attrs/_umap_4_umap_2D' } }

    builder = AnalysisJsonBuilder.new(project: project, loom_filepath: loom, anndata_mapping: mapping)
    doc = builder.stub(:relevant_runs, runs) { builder.call }
    result = Scfair::AnalysisPipelineValidator.new(JSON.generate(doc)).call

    assert_empty result[:errors]
    assert_empty result[:warnings].grep(/metadata_key/), result[:warnings].inspect
    items = doc['steps'].flat_map { |step| step['inputs'] + step['outputs'] }.select { |item| item['type'] == 'metadata_key' }
    assert_equal ['X', "layers['norm_1']", "var['_hvg_2_vst']", "obsm['_pca_3_pca_50D']", "obsm['_umap_4_umap_2D']",
                  "obs['_clust_5_leiden']", "var['_de_6_wilcoxon']"].sort, items.map { |item| item['location'] }.uniq.sort
  end

  # Older v8 parsing runs only stored "rails parse[...]": the builder rebuilds the parse.v8.py command. For an AnnData
  # input, --sel names the HDF5 group (Basic.h5ad_v8_sel_path: "X" -> /X, a layer name -> /layers/<name>) for every
  # AnnData parse type (Basic::ANNDATA_PARSE_FILE_TYPES: H5AD, ZARR, H5MU), as parse.rake does; other types keep the
  # stored value. Before commit 05c01b3e only H5AD was normalised.
  test 'reconstructed parse command normalises --sel for H5AD, ZARR and H5MU inputs' do
    project = Struct.new(:user_id, :key, :parsing_attrs_json, :organism_id, :input_filename, keyword_init: true)
                    .new(user_id: 1, key: 'SELTEST', parsing_attrs_json: '{}', organism_id: 35, input_filename: 'input')
    builder = AnalysisJsonBuilder.new(project: project, loom_filepath: 'parsing/output.loom')
    builder.define_singleton_method(:resolve_parsing_upload_location) { nil }
    sel_for = lambda do |file_type, sel_name|
      command = builder.send(:reconstruct_v8_parse_command, { 'file_type' => file_type, 'sel_name' => sel_name })
      command['opts'].find { |opt| opt['opt'] == '--sel' }&.dig('value')
    end

    %w[H5AD ZARR H5MU].each do |file_type|
      assert_equal '/layers/counts', sel_for.call(file_type, 'counts'), "--sel of a #{file_type} layer"
      assert_equal '/X', sel_for.call(file_type, 'X'), "--sel of the #{file_type} X"
    end
    assert_equal '/layers/counts', sel_for.call('zarr', 'counts'), 'the file type is compared in upper case'
    assert_equal 'counts', sel_for.call('LOOM', 'counts'), 'a Loom --sel is passed as stored'
  end
end
