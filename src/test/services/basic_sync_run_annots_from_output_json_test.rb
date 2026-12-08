# frozen_string_literal: true

require 'minitest/mock'
require 'tmpdir'
require 'fileutils'
require_relative 'test_base_without_fixtures'

class BasicSyncRunAnnotsFromOutputJsonTest < TestBaseWithoutFixtures
  setup do
    suffix = SecureRandom.hex(4)
    @user = register_for_test_cleanup(
      User.create!(email: "sync_dims_#{suffix}@example.com", password: 'password1234')
    )
    @project = create_test_project!(
      name: "Sync dims #{suffix}",
      key: "sd#{suffix[0, 6]}",
      user_id: @user.id
    )
    success = Status.find_by(name: 'success')
    assert success, 'statuses.success is required'

    @step = Step.find_by(name: 'parsing') || Step.order(:id).first
    assert @step, 'a step row is required'
    @run = register_for_test_cleanup(
      Run.create!(
        project_id: @project.id,
        step_id: @step.id,
        status_id: success.id,
        user_id: @user.id,
        lineage_run_ids: ''
      )
    )

    numeric_id = DataType.find_by(name: 'NUMERIC')&.id || 1
    discrete_id = DataType.find_by(name: 'DISCRETE')&.id || 3
    string_id = DataType.find_by(name: 'STRING')&.id || 2

    # Simulate corruption: vector annots wrongly given matrix shape (27998 x 2919).
    @gene_annot = register_for_test_cleanup(
      Annot.create!(
        project_id: @project.id,
        run_id: @run.id,
        store_run_id: @run.id,
        ori_run_id: @run.id,
        step_id: @step.id,
        filepath: 'parsing/output.loom',
        name: '/row_attrs/feature_biotype',
        dim: 2,
        data_type_id: discrete_id,
        nber_rows: 27998,
        nber_cols: 2919,
        user_id: @user.id,
        latest_version: true,
        version_nber: 1
      )
    )
    @cell_annot = register_for_test_cleanup(
      Annot.create!(
        project_id: @project.id,
        run_id: @run.id,
        store_run_id: @run.id,
        ori_run_id: @run.id,
        step_id: @step.id,
        filepath: 'parsing/output.loom',
        name: '/col_attrs/CellID',
        dim: 1,
        data_type_id: string_id,
        nber_rows: 27998,
        nber_cols: 2919,
        user_id: @user.id,
        latest_version: true,
        version_nber: 1
      )
    )
    @matrix_annot = register_for_test_cleanup(
      Annot.create!(
        project_id: @project.id,
        run_id: @run.id,
        store_run_id: @run.id,
        ori_run_id: @run.id,
        step_id: @step.id,
        filepath: 'parsing/output.loom',
        name: '/matrix',
        dim: 3,
        data_type_id: numeric_id,
        nber_rows: 27998,
        nber_cols: 2919,
        user_id: @user.id,
        latest_version: true,
        version_nber: 1
      )
    )

    @tmpdir = Dir.mktmpdir("sync_dims_#{suffix}")
    File.write(
      File.join(@tmpdir, 'output.json'),
      {
        'nber_rows' => 27998,
        'nber_cols' => 2919,
        'metadata' => [
          {
            'name' => '/row_attrs/feature_biotype',
            'on' => 'GENE',
            'type' => 'DISCRETE',
            'nber_rows' => 27998,
            'nber_cols' => 1
          },
          {
            'name' => '/col_attrs/CellID',
            'on' => 'CELL',
            'type' => 'STRING',
            'nber_rows' => 1,
            'nber_cols' => 2919
          }
        ]
      }.to_json
    )
  end

  teardown do
    FileUtils.remove_entry(@tmpdir) if @tmpdir && File.directory?(@tmpdir)
    [@matrix_annot, @cell_annot, @gene_annot].each { |a| a.destroy! if a&.persisted? }
    @run.destroy! if @run&.persisted?
    DelRun.where(user_id: @user.id).delete_all if @user
  end

  test 'sync uses per-metadata dims not top-level matrix shape' do
    logger = Logger.new(File::NULL)

    Basic.stub(:run_output_dir, ->(_run) { Pathname.new(@tmpdir) }) do
      assert Basic.sync_run_annots_from_output_json!(logger, @run)
    end

    @gene_annot.reload
    @cell_annot.reload
    @matrix_annot.reload

    assert_equal 27998, @gene_annot.nber_rows
    assert_equal 1, @gene_annot.nber_cols
    assert_equal 1, @cell_annot.nber_rows
    assert_equal 2919, @cell_annot.nber_cols
    # /matrix is not in metadata[]; sync must not change it via top-level dims alone
    assert_equal 27998, @matrix_annot.nber_rows
    assert_equal 2919, @matrix_annot.nber_cols
  end

  test 'dry_run reports changes without writing' do
    logger = Logger.new(File::NULL)

    Basic.stub(:run_output_dir, ->(_run) { Pathname.new(@tmpdir) }) do
      plan = Basic.plan_sync_run_annots_from_output_json(@run)
      assert plan
      assert_equal 2, plan[:changes].size
      assert Basic.sync_run_annots_from_output_json!(logger, @run, dry_run: true)
    end

    @gene_annot.reload
    @cell_annot.reload
    assert_equal 2919, @gene_annot.nber_cols
    assert_equal 27998, @cell_annot.nber_rows
  end

  test 'plan_matrix_shaped_vector_annot_repairs uses dim without output.json' do
    plan = Basic.plan_matrix_shaped_vector_annot_repairs(run_id: @run.id)
    by_name = plan[:changes].index_by { |c| c[:name] }

    gene = by_name['/row_attrs/feature_biotype']
    cell = by_name['/col_attrs/CellID']
    assert gene, 'expected gene vector candidate'
    assert cell, 'expected cell vector candidate'
    assert_equal [27998, 1], [gene[:to_rows], gene[:to_cols]]
    assert_equal [1, 2919], [cell[:to_rows], cell[:to_cols]]
    refute by_name.key?('/matrix')
  end

  test 'normalize_vector_metadata_dims repairs FilterCols GENE stamp including negative rows' do
    negative = Basic.normalize_vector_metadata_dims!(
      'on' => 'GENE', 'nber_rows' => -31865, 'nber_cols' => 33694
    )
    assert_equal 33694, negative['nber_rows']
    assert_equal 1, negative['nber_cols']

    positive = Basic.normalize_vector_metadata_dims!(
      'on' => 'GENE', 'nber_rows' => 33594, 'nber_cols' => 33694
    )
    assert_equal 33694, positive['nber_rows']
    assert_equal 1, positive['nber_cols']

    # Real varm-shaped gene embedding must stay untouched
    varm = Basic.normalize_vector_metadata_dims!(
      'on' => 'GENE', 'nber_rows' => 33694, 'nber_cols' => 50
    )
    assert_equal 33694, varm['nber_rows']
    assert_equal 50, varm['nber_cols']
  end

  test 'plan_matrix_shaped_vector_annot_repairs catches FilterCols GENE negative rows' do
    stamped = register_for_test_cleanup(
      Annot.create!(
        project_id: @project.id,
        run_id: @run.id,
        store_run_id: @run.id,
        ori_run_id: @run.id,
        step_id: @step.id,
        filepath: 'parsing/output.loom',
        name: '/row_attrs/_StableID',
        dim: 2,
        data_type_id: DataType.find_by(name: 'NUMERIC')&.id || 1,
        nber_rows: -31865,
        nber_cols: 27998,
        user_id: @user.id,
        latest_version: true,
        version_nber: 1
      )
    )

    plan = Basic.plan_matrix_shaped_vector_annot_repairs(run_id: @run.id)
    change = plan[:changes].find { |c| c[:name] == '/row_attrs/_StableID' }
    assert change, 'expected FilterCols GENE stamp repair'
    assert_equal [27998, 1], [change[:to_rows], change[:to_cols]]
    assert_equal 'filter_cols_vector_stamp', change[:source]
  ensure
    stamped&.destroy! if stamped&.persisted?
  end
end
