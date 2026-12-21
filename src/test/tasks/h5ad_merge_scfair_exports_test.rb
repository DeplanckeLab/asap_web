# frozen_string_literal: true

require 'test_helper'
require 'rake'

# h5ad:merge_scfair_exports folds the former second export (*.scfair.h5ad) into output.h5ad.
class H5adMergeScfairExportsTest < ActiveSupport::TestCase
  REPEATED_GENES = { 'n_genes' => 5, 'n_repeated_ids' => 1, 'n_repeated_rows' => 2, 'n_unknown' => 0 }.freeze
  UNIQUE_GENES = { 'n_genes' => 3, 'n_repeated_ids' => 0, 'n_repeated_rows' => 0, 'n_unknown' => 0 }.freeze
  LOOM = 'parsing/output.loom'

  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('h5ad:merge_scfair_exports')
    @image, @step, @std_method = Basic.export_h5ad_step_and_std_method
    skip 'export_h5ad not configured' unless @step && @std_method

    @user = register_for_test_cleanup(User.create!(email: "merge_#{SecureRandom.hex(4)}@example.com", password: 'password1234'))
    @project = create_test_project!(user_id: @user.id, input_filename: 'input_file.loom')
    @project.update_columns(archive_status_id: 1)
    @dir = Basic.project_user_dir(@project)
    FileUtils.mkdir_p(@dir + 'parsing')
    File.write(@dir + LOOM, 'loom')
    File.write(@dir + 'parsing/output.h5ad', 'plain')
    File.write(@dir + 'parsing/output.scfair.h5ad', 'scfair')

    @gene_index = UNIQUE_GENES
    test_case = self
    @original_loom_gene_index = Basic.method(:loom_gene_index)
    Basic.define_singleton_method(:loom_gene_index) { |_project, _loom_rel| test_case.instance_variable_get(:@gene_index) }
  end

  teardown do
    Basic.define_singleton_method(:loom_gene_index, @original_loom_gene_index) if @original_loom_gene_index
    FileUtils.rm_rf(@dir) if @dir
    ENV.delete('APPLY')
    ENV.delete('ONLY')
  end

  def run_for(output, policy = nil)
    attrs = { 'input_loom' => LOOM, 'output_h5ad_abs' => (@dir + output).to_s }
    attrs['scfair_genes'] = policy if policy
    register_for_test_cleanup(
      Run.create!(project_id: @project.id, step_id: @step.id, std_method_id: @std_method.id, status_id: 3,
                  user_id: @user.id, command_json: '{}', attrs_json: attrs.to_json)
    )
  end

  def merge(apply:)
    ENV['APPLY'] = apply ? '1' : '0'
    ENV['ONLY'] = @project.key
    task = Rake::Task['h5ad:merge_scfair_exports']
    task.reenable
    capture_io { task.invoke }.first
  end

  test 'the dry run changes nothing' do
    run_for('parsing/output.h5ad')
    run_for('parsing/output.scfair.h5ad', 'keep_max')
    out = merge(apply: false)

    assert_match(/becomes parsing\/output.h5ad/, out)
    assert_equal 'scfair', File.read(@dir + 'parsing/output.scfair.h5ad')
    assert_equal 'plain', File.read(@dir + 'parsing/output.h5ad')
  end

  test 'without genes to reduce the newer file is kept' do
    run_for('parsing/output.scfair.h5ad', 'keep_max')
    run_for('parsing/output.h5ad')
    merge(apply: true)

    refute (@dir + 'parsing/output.scfair.h5ad').exist?
    assert_equal 'plain', File.read(@dir + 'parsing/output.h5ad')
  end

  # The scFAIR file matches the saved choice: it becomes output.h5ad and its run the latest export of the loom, even
  # when a plain export ran after it.
  test 'with genes to reduce the scFAIR file made with the saved choice replaces output.h5ad' do
    @gene_index = REPEATED_GENES
    @project.update!(scfair_gene_policy: 'sum')
    scfair = run_for('parsing/output.scfair.h5ad', 'sum')
    later_plain = run_for('parsing/output.h5ad')
    merge(apply: true)

    refute (@dir + 'parsing/output.scfair.h5ad').exist?
    assert_equal 'scfair', File.read(@dir + 'parsing/output.h5ad')
    assert_equal scfair.id, Basic.latest_h5ad_export_run(@project, LOOM)&.id
    assert_equal 'sum', Basic.h5ad_export_run_gene_policy(scfair.reload)
    assert_match(/\.superseded\z/, JSON.parse(later_plain.reload.attrs_json)['output_h5ad_abs'])
  end

  test 'a scFAIR file made with another choice than the saved one is deleted' do
    @gene_index = REPEATED_GENES
    @project.update!(scfair_gene_policy: 'sum')
    run_for('parsing/output.h5ad')
    run_for('parsing/output.scfair.h5ad', 'keep_max')
    merge(apply: true)

    refute (@dir + 'parsing/output.scfair.h5ad').exist?
    assert_equal 'plain', File.read(@dir + 'parsing/output.h5ad')
  end

  test 'an archived project is left as it is' do
    @project.update_columns(archive_status_id: 3)
    run_for('parsing/output.scfair.h5ad', 'keep_max')
    out = merge(apply: true)

    assert_match(/archived/, out)
    assert (@dir + 'parsing/output.scfair.h5ad').exist?
  end
end
