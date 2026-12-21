# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'

class BasicH5adExportStatusTest < ActiveSupport::TestCase
  setup do
    @tmp_root = Dir.mktmpdir('h5ad_export_status')
    @prev_user_data_dir = ENV['USER_DATA_DIR']
    ENV['USER_DATA_DIR'] = @tmp_root

    @user = register_for_test_cleanup(User.create!(email: "h5ad_#{SecureRandom.hex(4)}@example.com", password: 'password1234'))
    @project = create_test_project!(user_id: @user.id, input_filename: 'input_file.loom')
    @project_dir = Pathname.new(@tmp_root) + @user.id.to_s + @project.key
    FileUtils.mkdir_p(@project_dir + 'parsing')
    @loom_rel = 'parsing/output.loom'
    @loom_abs = @project_dir + @loom_rel
    @h5ad_abs = @project_dir + 'parsing/output.h5ad'
    File.write(@loom_abs, 'loom-bytes')
    # The test looms are no HDF5 files: their gene IDs are given here (unique by default: no gene choice).
    @gene_index = UNIQUE_GENES
    test_case = self
    @original_loom_gene_index = Basic.method(:loom_gene_index)
    Basic.define_singleton_method(:loom_gene_index) { |_project, _loom_rel| test_case.instance_variable_get(:@gene_index) }
  end

  UNIQUE_GENES = { 'n_genes' => 3, 'n_repeated_ids' => 0, 'n_repeated_rows' => 0, 'n_unknown' => 0 }.freeze
  REPEATED_GENES = { 'n_genes' => 5, 'n_repeated_ids' => 1, 'n_repeated_rows' => 2, 'n_unknown' => 1 }.freeze

  teardown do
    Basic.define_singleton_method(:loom_gene_index, @original_loom_gene_index) if @original_loom_gene_index
    ENV['USER_DATA_DIR'] = @prev_user_data_dir
    FileUtils.rm_rf(@tmp_root) if @tmp_root && File.exist?(@tmp_root)
  end

  test 'h5ad_rel_path_for_loom swaps extension' do
    assert_equal 'parsing/output.h5ad', Basic.h5ad_rel_path_for_loom('parsing/output.loom')
  end

  # One export per loom. For a loom with genes sharing an Ensembl ID, it is out of date once the project's saved gene
  # choice differs from the one it used (an older export without one kept every row); without a saved choice it stays.
  test 'h5ad_export_status is stale when the saved gene choice differs, only for a loom that needs one' do
    File.write(@h5ad_abs, 'h5ad-bytes')
    FileUtils.touch(@h5ad_abs, mtime: Time.now + 2)
    run_for = lambda do |attrs|
      Struct.new(:status_id, :attrs_json, :docker_build).new(3, attrs.to_json, nil)
    end
    keep_max = run_for.call('gene_policy' => 'keep_max', 'scfair_genes' => 'keep_max')
    older_plain = run_for.call({})

    with_h5ad_matrix_x do
      @gene_index = REPEATED_GENES
      assert_equal 'ready', Basic.h5ad_export_status(@project, @loom_rel, run: older_plain), 'no saved choice'
      @project.update!(scfair_gene_policy: 'sum')
      assert_equal 'stale', Basic.h5ad_export_status(@project, @loom_rel, run: keep_max)
      assert_equal 'stale', Basic.h5ad_export_status(@project, @loom_rel, run: older_plain)
      assert_equal 'ready', Basic.h5ad_export_status(@project, @loom_rel, run: run_for.call('gene_policy' => 'sum'))
      @project.update!(scfair_gene_policy: 'keep_all')
      assert_equal 'ready', Basic.h5ad_export_status(@project, @loom_rel, run: older_plain)

      @gene_index = UNIQUE_GENES
      @project.update!(scfair_gene_policy: 'sum')
      assert_equal 'ready', Basic.h5ad_export_status(@project, @loom_rel, run: keep_max), 'nothing to reduce'
    end
  end

  test 'latest_h5ad_export_run skips runs of the former scFAIR export, which wrote another file' do
    export_step = Step.order(:id).first
    skip 'no Step row' unless export_step
    std_method = Struct.new(:id).new(nil)

    make_run = lambda do |attrs|
      register_for_test_cleanup(
        Run.create!(project_id: @project.id, step_id: export_step.id, status_id: 3,
                    user_id: @user.id, attrs_json: attrs.to_json, command_json: '{}')
      )
    end
    plain = make_run.call('input_loom' => @loom_rel, 'output_h5ad_abs' => @h5ad_abs.to_s)
    make_run.call('input_loom' => @loom_rel, 'scfair_genes' => 'keep_first',
                  'output_h5ad_abs' => (@project_dir + 'parsing/output.scfair.h5ad').to_s)
    make_run.call('input_loom' => 'cell_filtering/output.loom', 'gene_policy' => 'sum')

    Basic.stub(:export_h5ad_step_and_std_method, [Object.new, export_step, std_method]) do
      assert_equal plain.id, Basic.latest_h5ad_export_run(@project, @loom_rel)&.id
    end
    assert_equal 'keep_all', Basic.h5ad_export_run_gene_policy(plain), 'an older export kept every row'
    assert_equal 'keep_first', Basic.h5ad_export_run_gene_policy(
      Struct.new(:attrs_json).new({ 'scfair_genes' => 'keep_first' }.to_json)
    )
    assert_nil Basic.h5ad_export_run_gene_policy(nil)
  end

  # Keeping every row is a choice, but not for a project that is public or being made public.
  test 'keep_all is a valid gene policy that is never selectable for publication' do
    @project.update!(scfair_gene_policy: 'keep_all')
    refute Scfair::GenePolicy.reduces?('keep_all')
    assert Scfair::GenePolicy.selectable?('keep_all', @project)
    refute Scfair::GenePolicy.selectable?('keep_all', @project, publishing: true)
    assert Scfair::GenePolicy.selectable?('sum', @project, publishing: true)
    @project.public = true
    refute Scfair::GenePolicy.selectable?('keep_all', @project)
    assert_raises(ActiveRecord::RecordInvalid) { @project.update!(scfair_gene_policy: 'mean') }
  end

  test 'find_or_start_h5ad_export asks for a gene choice when the loom needs one and none is given' do
    image, export_step, std_method = Basic.export_h5ad_step_and_std_method
    skip 'export_h5ad not configured' unless image && export_step && std_method

    @gene_index = REPEATED_GENES
    result = Basic.find_or_start_h5ad_export(Rails.logger, @project, @loom_rel, @user.id)
    assert result[:needs_gene_policy]
    assert_nil result[:run]
    assert_match(/choose how to handle genes sharing an Ensembl ID/, result[:error])

    @project.public = true
    result = Basic.find_or_start_h5ad_export(Rails.logger, @project, @loom_rel, @user.id, gene_policy: 'keep_all')
    assert result[:needs_gene_policy]
    assert_match(/not possible for a public project/, result[:error])
  end

  test 'find_or_start_h5ad_export records the gene choice, passed to the exporter only when it reduces' do
    version = Version.order(:id).first
    skip 'no Version row' unless version
    @project.update!(version_id: version.id)
    image, export_step, std_method = Basic.export_h5ad_step_and_std_method
    skip 'export_h5ad not configured' unless image && export_step && std_method
    # As configured by reference_data:export_h5ad_v8_std_methods (in memory only).
    std_method.command_json = "#{std_method.command_json} --scfair_genes" unless std_method.command_json.to_s.include?('scfair_genes')

    @gene_index = REPEATED_GENES
    attrs_of = lambda do |**kwargs|
      run = nil
      stubs = {
        [Basic, :export_h5ad_step_and_std_method] => [image, export_step, std_method],
        [AnalysisJsonPersistService, :call] => ->(**) { { ok: true, annot_id: 1, nber_steps: 0 } },
        [Basic, :anndata_mapping_needs_update?] => false,
        [Basic, :asap_data_db_name_from_env!] => 'asap_data_v8',
        [Basic, :set_run] => ->(*) { true },
        [Basic, :exec_run] => ->(*) {}
      }
      call = lambda do
        result = Basic.find_or_start_h5ad_export(Rails.logger, @project, @loom_rel, @user.id, **kwargs)
        run = register_for_test_cleanup(result[:run]) if result[:run]
      end
      stubs.reduce(call) { |inner, ((target, name), value)| -> { target.stub(name, value) { inner.call } } }.call
      flunk 'no export run' unless run
      run.destroy!
      JSON.parse(run.attrs_json)
    end

    attrs = attrs_of.call(gene_policy: 'sum')
    assert_equal %w[sum sum], attrs.values_at('gene_policy', 'scfair_genes')
    attrs = attrs_of.call(gene_policy: 'keep_all')
    assert_equal 'keep_all', attrs['gene_policy']
    refute attrs.key?('scfair_genes'), 'keep_all is no exporter option: every row is written'
    attrs = attrs_of.call(default_policy: true)
    assert_equal 'keep_max', attrs['gene_policy'], 'a visitor export uses the default'

    @gene_index = UNIQUE_GENES
    attrs = attrs_of.call(gene_policy: 'sum')
    refute attrs.key?('gene_policy'), 'nothing to reduce: exported as it is'
  end

  test 'normalize_project_loom_rel rejects path escape and non-loom' do
    assert_raises(ArgumentError) { Basic.normalize_project_loom_rel('../x.loom') }
    assert_raises(ArgumentError) { Basic.normalize_project_loom_rel('parsing/output.h5ad') }
    assert_equal 'parsing/output.loom', Basic.normalize_project_loom_rel('/parsing/output.loom')
  end

  def with_h5ad_matrix_x(exists: true, &block)
    H5DataService.stub(:metadata_dataset_exists?, exists, &block)
  end

  test 'h5ad_export_status missing when no file and no run' do
    assert_equal 'missing', Basic.h5ad_export_status(@project, @loom_rel, run: nil)
  end

  test 'h5ad_export_status missing when h5ad exists without matrix X' do
    File.write(@h5ad_abs, 'h5ad-bytes')
    with_h5ad_matrix_x(exists: false) do
      assert_equal 'missing', Basic.h5ad_export_status(@project, @loom_rel, run: nil)
    end
  end

  test 'h5ad_export_status failed when export succeeded but h5ad has no matrix X' do
    File.write(@h5ad_abs, 'h5ad-bytes')
    done_run = Struct.new(:status_id).new(3)
    with_h5ad_matrix_x(exists: false) do
      assert_equal 'failed', Basic.h5ad_export_status(@project, @loom_rel, run: done_run)
    end
  end

  test 'h5ad_export_status ready when h5ad exists and is not older than loom' do
    File.write(@h5ad_abs, 'h5ad-bytes')
    FileUtils.touch(@h5ad_abs, mtime: Time.now + 2)
    with_h5ad_matrix_x do
      assert_equal 'ready', Basic.h5ad_export_status(@project, @loom_rel, run: nil)
    end
  end

  # An H5AD written by another asap_run image than the one pinned now was made by older export code.
  test 'h5ad_export_status stale when the export ran on another image than the pinned one' do
    File.write(@h5ad_abs, 'h5ad-bytes')
    FileUtils.touch(@h5ad_abs, mtime: Time.now + 2)
    build = Struct.new(:tag)
    run_on = ->(tag) { Struct.new(:status_id, :attrs_json, :docker_build).new(3, '{}', tag && build.new(tag)) }
    with_h5ad_matrix_x do
      Basic.stub(:pinned_asap_run_tag, 'v8.12') do
        assert_equal 'ready', Basic.h5ad_export_status(@project, @loom_rel, run: run_on.call('v8.12'))
        assert_equal 'stale', Basic.h5ad_export_status(@project, @loom_rel, run: run_on.call('v8.11'))
        assert_equal 'ready', Basic.h5ad_export_status(@project, @loom_rel, run: run_on.call(nil)),
                     'a run without a recorded build is not judged'
      end
      Basic.stub(:pinned_asap_run_tag, '') do
        assert_equal 'ready', Basic.h5ad_export_status(@project, @loom_rel, run: run_on.call('v8.11')),
                     'no pin: not judged'
      end
    end
  end

  # A compliance fix writes metadata without an analysis run: its new Annot makes the H5AD out of date.
  test 'h5ad_export_status stale when an Annot of the loom was created after the H5AD' do
    File.write(@h5ad_abs, 'h5ad-bytes')
    FileUtils.touch(@h5ad_abs, mtime: Time.now - 60)
    make_annot = lambda do |name|
      register_for_test_cleanup(
        Annot.create!(project_id: @project.id, user_id: @user.id, name: name, filepath: @loom_rel, dim: 2,
                      nber_rows: 10, nber_cols: 1)
      )
    end

    with_h5ad_matrix_x do
      make_annot.call('/attrs/analysis_pipeline')
      assert_equal 'ready', Basic.h5ad_export_status(@project, @loom_rel, run: nil),
                   'analysis_pipeline is rewritten by ASAP itself'
      make_annot.call('/row_attrs/feature_is_filtered')
      assert_equal 'stale', Basic.h5ad_export_status(@project, @loom_rel, run: nil)
      FileUtils.touch(@h5ad_abs, mtime: Time.now + 60)
      assert_equal 'ready', Basic.h5ad_export_status(@project, @loom_rel, run: nil), 'exported again after the fix'
    end
  end

  test 'h5ad_export_status ready when loom mtime is newer but no newer analyses' do
    File.write(@h5ad_abs, 'h5ad-bytes')
    FileUtils.touch(@h5ad_abs, mtime: Time.now)
    sleep 0.05
    FileUtils.touch(@loom_abs, mtime: Time.now + 5)
    with_h5ad_matrix_x do
      assert_equal 'ready', Basic.h5ad_export_status(@project, @loom_rel, run: nil)
    end
  end

  test 'h5ad_export_status stale when successful analysis is newer than h5ad' do
    File.write(@h5ad_abs, 'h5ad-bytes')
    old_time = Time.now - 120
    FileUtils.touch(@h5ad_abs, mtime: old_time)

    step = Step.find_by(name: 'parsing')
    skip 'parsing step missing' unless step

    run = register_for_test_cleanup(
      Run.create!(
        project_id: @project.id,
        step_id: step.id,
        status_id: 3,
        user_id: @user.id,
        created_at: Time.now,
        submitted_at: Time.now,
        attrs_json: '{}',
        command_json: '{}'
      )
    )
    register_for_test_cleanup(
      Annot.create!(
        project_id: @project.id,
        user_id: @user.id,
        run_id: run.id,
        name: '/matrix',
        dim: 3,
        filepath: @loom_rel,
        nber_rows: 10,
        nber_cols: 5
      )
    )

    with_h5ad_matrix_x do
      assert_equal 'stale', Basic.h5ad_export_status(@project, @loom_rel, run: nil)
    end
  end

  test 'h5ad_export_status ready when analysis is older than h5ad' do
    step = Step.find_by(name: 'parsing')
    skip 'parsing step missing' unless step

    run = register_for_test_cleanup(
      Run.create!(
        project_id: @project.id,
        step_id: step.id,
        status_id: 3,
        user_id: @user.id,
        created_at: Time.now - 300,
        submitted_at: Time.now - 300,
        attrs_json: '{}',
        command_json: '{}'
      )
    )
    register_for_test_cleanup(
      Annot.create!(
        project_id: @project.id,
        user_id: @user.id,
        run_id: run.id,
        name: '/matrix',
        dim: 3,
        filepath: @loom_rel,
        nber_rows: 10,
        nber_cols: 5
      )
    )

    File.write(@h5ad_abs, 'h5ad-bytes')
    FileUtils.touch(@h5ad_abs, mtime: Time.now)
    with_h5ad_matrix_x do
      assert_equal 'ready', Basic.h5ad_export_status(@project, @loom_rel, run: nil)
    end
  end

  test 'find_or_start_h5ad_export skips refresh when h5ad is ready and mapping unchanged' do
    image, export_step, std_method = Basic.export_h5ad_step_and_std_method
    skip 'export_h5ad not configured' unless image && export_step && std_method

    File.write(@h5ad_abs, 'h5ad-bytes')
    FileUtils.touch(@h5ad_abs, mtime: Time.now + 2)

    with_h5ad_matrix_x do
      Basic.stub(:anndata_mapping_needs_update?, false) do
        AnalysisJsonPersistService.stub(:call, ->(**) { flunk 'should not refresh analysis_pipeline' }) do
          AnndataMappingPersistService.stub(:call, ->(**) { flunk 'should not refresh anndata_mapping' }) do
            result = Basic.find_or_start_h5ad_export(Rails.logger, @project, @loom_rel, @user.id)
            assert_equal 'ready', result[:h5ad_status]
            assert_nil result[:error]
          end
        end
      end
    end
  end

  test 'find_or_start_h5ad_export rebuilds h5ad when stale even if mapping unchanged' do
    File.write(@h5ad_abs, 'h5ad-bytes')
    FileUtils.touch(@h5ad_abs, mtime: Time.now - 120)

    step = Step.find_by(name: 'parsing')
    skip 'parsing step missing' unless step
    version = Version.order(:id).first
    skip 'no Version row' unless version
    @project.update!(version_id: version.id)

    image, export_step, std_method = Basic.export_h5ad_step_and_std_method
    skip 'export_h5ad not configured' unless image && export_step && std_method

    run = register_for_test_cleanup(
      Run.create!(
        project_id: @project.id,
        step_id: step.id,
        status_id: 3,
        user_id: @user.id,
        created_at: Time.now,
        submitted_at: Time.now,
        attrs_json: '{}',
        command_json: '{}'
      )
    )
    register_for_test_cleanup(
      Annot.create!(
        project_id: @project.id,
        user_id: @user.id,
        run_id: run.id,
        name: '/matrix',
        dim: 3,
        filepath: @loom_rel,
        nber_rows: 10,
        nber_cols: 5
      )
    )

    with_h5ad_matrix_x do
      assert_equal 'stale', Basic.h5ad_export_status(@project, @loom_rel, run: nil)

      mapping_calls = []
      pipeline_calls = []
      Basic.stub(:anndata_mapping_needs_update?, false) do
        AnalysisJsonPersistService.stub(
          :call,
          lambda { |**kwargs|
            pipeline_calls << kwargs[:loom_filepath]
            { ok: true, loom_filepath: kwargs[:loom_filepath], annot_id: 1, nber_steps: 0 }
          }
        ) do
          AnndataMappingPersistService.stub(
            :call,
            lambda { |**|
              mapping_calls << true
              { ok: true, changed: true }
            }
          ) do
            Basic.stub(:asap_data_db_name_from_env!, 'asap_data_v8') do
              Basic.stub(:set_run, ->(*) { true }) do
                Basic.stub(:exec_run, ->(*) {}) do
                  result = Basic.find_or_start_h5ad_export(Rails.logger, @project, @loom_rel, @user.id)
                  assert_empty mapping_calls, 'anndata_mapping must not be rewritten when unchanged'
                  assert_equal [@loom_rel], pipeline_calls
                  assert result[:run], "expected export run, got error=#{result[:error]}"
                  register_for_test_cleanup(result[:run])
                end
              end
            end
          end
        end
      end
    end
  end

  test 'h5ad_export_status pending and running from run status' do
    pending_run = Struct.new(:status_id).new(1)
    running_run = Struct.new(:status_id).new(2)
    failed_run = Struct.new(:status_id).new(4)
    assert_equal 'pending', Basic.h5ad_export_status(@project, @loom_rel, run: pending_run)
    assert_equal 'running', Basic.h5ad_export_status(@project, @loom_rel, run: running_run)
    assert_equal 'failed', Basic.h5ad_export_status(@project, @loom_rel, run: failed_run)
  end

  test 'get_file no longer contains sync sceasy convert block' do
    source = File.read(Rails.root.join('app/controllers/projects_controller.rb'))
    refute_match(/CREATE H5AD file/, source)
    refute_match(/sceasy::convertFormat/, source)
  end

  test 'toggle_public starts publication via ProjectPublicationService' do
    source = File.read(Rails.root.join('app/controllers/projects_controller.rb'))
    toggle = source[/def toggle_public\n(.*?)private :publication_status_payload/m, 1]
    assert toggle, 'expected to find toggle_public method body'
    refute_match(/refresh_analysis_pipeline_for_project/, toggle)
    assert_match(/ProjectPublicationService\.start!/, toggle)
    assert_match(/ProjectPublicationService\.cancel!/, toggle)
    refute_match(/@project\.public = true/, toggle)
  end

  test 'get_latest_asap_docker picks highest major tag' do
    latest = Basic.get_latest_asap_docker
    assert latest, 'expected an asap_run DockerImage row'
    assert_equal ENV.fetch('ASAP_DOCKER_NAME'), latest.name
    majors = DockerImage.where(name: latest.name).map { |di| Basic.asap_docker_major_version(di) }
    assert_equal majors.max, Basic.asap_docker_major_version(latest)
  end

  test 'h_env_with_asap_run_docker overrides name and tag without mutating input' do
    latest = Basic.get_latest_asap_docker
    assert latest
    original = {
      'docker_images' => {
        'asap_run' => { 'name' => 'fabdavid/asap_run', 'tag' => 'v4', 'call' => 'docker run #image_name -c' }
      }
    }
    patched = Basic.h_env_with_asap_run_docker(original, latest)
    assert_equal 'v4', original.dig('docker_images', 'asap_run', 'tag')
    assert_equal latest.tag, patched.dig('docker_images', 'asap_run', 'tag')
    assert_equal latest.name, patched.dig('docker_images', 'asap_run', 'name')
    assert_equal 'docker run #image_name -c', patched.dig('docker_images', 'asap_run', 'call')
  end

  test 'export_h5ad_step_and_std_method resolves from latest docker image' do
    image, step, std_method = Basic.export_h5ad_step_and_std_method
    skip 'export_h5ad not upserted in this DB' unless step && std_method
    assert_equal image.id, step.docker_image_id
    assert_equal image.id, std_method.docker_image_id
    assert_equal 'export_h5ad', step.name
    assert_equal 'loom_to_h5ad', std_method.name
  end

  test 'project_matrix_loom_rels returns distinct dim-3 matrix loom paths' do
    register_for_test_cleanup(
      Annot.create!(
        project_id: @project.id,
        user_id: @user.id,
        name: '/matrix',
        dim: 3,
        filepath: 'parsing/output.loom',
        nber_rows: 10,
        nber_cols: 5
      ),
      Annot.create!(
        project_id: @project.id,
        user_id: @user.id,
        name: '/col_attrs/CellID',
        dim: 1,
        filepath: 'parsing/output.loom',
        nber_rows: 1,
        nber_cols: 5
      ),
      Annot.create!(
        project_id: @project.id,
        user_id: @user.id,
        name: '/matrix',
        dim: 3,
        filepath: 'cell_filtering/output.loom',
        nber_rows: 8,
        nber_cols: 4
      ),
      Annot.create!(
        project_id: @project.id,
        user_id: @user.id,
        name: '/matrix',
        dim: 3,
        filepath: 'parsing/output.h5ad',
        nber_rows: 10,
        nber_cols: 5
      )
    )

    assert_equal(
      ['cell_filtering/output.loom', 'parsing/output.loom'],
      Basic.project_matrix_loom_rels(@project)
    )
  end

  test 'ensure_h5ad_exports_for_project starts export for each matrix loom' do
    register_for_test_cleanup(
      Annot.create!(
        project_id: @project.id,
        user_id: @user.id,
        name: '/matrix',
        dim: 3,
        filepath: 'parsing/output.loom',
        nber_rows: 10,
        nber_cols: 5
      ),
      Annot.create!(
        project_id: @project.id,
        user_id: @user.id,
        name: '/matrix',
        dim: 3,
        filepath: 'cell_filtering/output.loom',
        nber_rows: 8,
        nber_cols: 4
      )
    )
    FileUtils.mkdir_p(@project_dir + 'cell_filtering')
    File.write(@project_dir + 'cell_filtering/output.loom', 'loom-bytes')

    started = []
    Basic.stub(
      :find_or_start_h5ad_export,
      lambda { |_logger, project, loom_rel, user_id, default_policy: false|
        assert_equal @project.id, project.id
        assert_equal @user.id, user_id
        started << [loom_rel, default_policy]
        { run: nil, h5ad_status: 'pending', error: nil }
      }
    ) do
      results = Basic.ensure_h5ad_exports_for_project(Rails.logger, @project, @user.id)
      assert_equal 2, results.size
      assert_equal [['cell_filtering/output.loom', false], ['parsing/output.loom', false]], started.sort

      # Catalog imports: a loom needing a gene choice nobody made uses the default.
      started.clear
      Basic.ensure_h5ad_exports_for_project(Rails.logger, @project, @user.id, default_policy: true)
      assert_equal [true, true], started.map(&:last)
    end
  end

  test 'ensure_h5ad_exports_for_project returns empty when no matrix looms' do
    results = Basic.ensure_h5ad_exports_for_project(Rails.logger, @project, @user.id)
    assert_equal [], results
  end

  test 'refresh_analysis_pipeline_for_project updates each matrix loom' do
    register_for_test_cleanup(
      Annot.create!(
        project_id: @project.id,
        user_id: @user.id,
        name: '/matrix',
        dim: 3,
        filepath: 'parsing/output.loom',
        nber_rows: 10,
        nber_cols: 5
      ),
      Annot.create!(
        project_id: @project.id,
        user_id: @user.id,
        name: '/matrix',
        dim: 3,
        filepath: 'cell_filtering/output.loom',
        nber_rows: 8,
        nber_cols: 4
      )
    )
    FileUtils.mkdir_p(@project_dir + 'cell_filtering')
    File.write(@project_dir + 'cell_filtering/output.loom', 'loom-bytes')

    called = []
    mapping_called = []
    AnalysisJsonPersistService.stub(
      :call,
      lambda { |project:, loom_filepath:|
        assert_equal @project.id, project.id
        called << loom_filepath
        { ok: true, loom_filepath: loom_filepath, annot_id: 1, nber_steps: 0 }
      }
    ) do
      AnndataMappingPersistService.stub(
        :call,
        lambda { |project:, loom_filepath:, input_group: nil, only_if_changed: false|
          assert_equal @project.id, project.id
          mapping_called << loom_filepath
          { ok: true, changed: true, loom_filepath: loom_filepath, annot_id: 2, x_path: '/matrix', nber_obsm: 0 }
        }
      ) do
        results = Basic.refresh_analysis_pipeline_for_project(Rails.logger, @project)
        assert_equal 2, results.size
        assert results.all? { |r| r[:ok] }
        assert_equal ['cell_filtering/output.loom', 'parsing/output.loom'], called.sort
        assert_equal ['cell_filtering/output.loom', 'parsing/output.loom'], mapping_called.sort
      end
    end
  end

  test 'refresh_analysis_pipeline_for_project returns empty when no matrix looms' do
    results = Basic.refresh_analysis_pipeline_for_project(Rails.logger, @project)
    assert_equal [], results
  end

  # The downloads window shows this text under a failed export (run_output_dir is stubbed: no Run row needed).
  def with_export_run_dir(output_json: nil)
    run_dir = @project_dir + 'export_h5ad' + '838706'
    FileUtils.mkdir_p(run_dir)
    File.write(run_dir + 'output.json', output_json.to_json) if output_json
    Basic.stub(:run_output_dir, run_dir) { yield }
  end

  test 'h5ad_export_error is nil unless the export failed' do
    run = Struct.new(:id, :status_id, :error).new(1, 3, nil)
    assert_nil Basic.h5ad_export_error(run, 'ready')
    assert_nil Basic.h5ad_export_error(nil, 'failed')
  end

  test 'h5ad_export_error shows the displayed_error of the export output.json before runs.error' do
    run = Struct.new(:id, :status_id, :error).new(1, 4, 'SLURM job finished with status: failed')
    message = 'Loom to H5AD conversion failed: Accession values are not unique (27929 unique / 27998)'
    with_export_run_dir(output_json: { displayed_error: message }) do
      assert_equal message, Basic.h5ad_export_error(run, 'failed')
    end
    with_export_run_dir(output_json: { displayed_error: ['first', ' ', 'second'] }) do
      assert_equal "first\nsecond", Basic.h5ad_export_error(run, 'failed')
    end
  end

  test 'h5ad_export_error falls back to runs.error, then to the run status' do
    with_export_run_dir do
      failed = Struct.new(:id, :status_id, :error).new(1, 4, ' SLURM job finished with status: failed ')
      assert_equal 'SLURM job finished with status: failed', Basic.h5ad_export_error(failed, 'failed')
      stopped = Struct.new(:id, :status_id, :error).new(2, 5, nil)
      assert_equal 'The export was stopped.', Basic.h5ad_export_error(stopped, 'failed')
      done = Struct.new(:id, :status_id, :error).new(3, 3, nil)
      assert_match(/H5AD file is missing/, Basic.h5ad_export_error(done, 'failed'))
      unknown = Struct.new(:id, :status_id, :error).new(4, 4, nil)
      assert_nil Basic.h5ad_export_error(unknown, 'failed')
    end
  end
end
