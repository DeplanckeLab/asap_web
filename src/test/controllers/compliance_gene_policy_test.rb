# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'

# POST /compliance/projects/:id/gene_policy: how the H5AD export (output.h5ad, one per loom) handles genes sharing an
# Ensembl ID or not found in Ensembl (Scfair::GenePolicy), and with export=1 the export of every matrix loom. Also the
# H5AD export box of the compliance page.
class ComplianceGenePolicyTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  UNIQUE_GENES = { 'n_genes' => 35_477, 'n_repeated_ids' => 0, 'n_repeated_rows' => 0, 'n_unknown' => 0 }.freeze
  REPEATED_GENES = { 'n_genes' => 100, 'n_repeated_ids' => 2, 'n_repeated_rows' => 5, 'n_unknown' => 3 }.freeze

  setup do
    @owner = register_for_test_cleanup(
      User.create!(email: "genepol_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    @project = create_test_project!(user_id: @owner.id)
    register_for_test_cleanup(
      Annot.create!(project_id: @project.id, user_id: @owner.id, name: '/matrix', dim: 3,
                    filepath: 'parsing/output.loom', nber_rows: 10, nber_cols: 5)
    )
    @project_dir = Pathname.new(ENV.fetch('USER_DATA_DIR')).join(@owner.id.to_s, @project.key)
    FileUtils.mkdir_p(@project_dir.join('parsing'))
    # The project went through compliance (a changed choice re-validates it).
    File.write(@project_dir.join('cxg_validation_result.json'),
               { valid: false, errors: [], warnings: [], validated_at: Time.current.iso8601 }.to_json)
    @gene_index = REPEATED_GENES
    test_case = self
    @original_loom_gene_index = Basic.method(:loom_gene_index)
    Basic.define_singleton_method(:loom_gene_index) { |_project, _loom_rel| test_case.instance_variable_get(:@gene_index) }
  end

  teardown do
    Basic.define_singleton_method(:loom_gene_index, @original_loom_gene_index) if @original_loom_gene_index
    FileUtils.rm_rf(@project_dir) if @project_dir
  end

  def post_policy(params)
    post compliance_project_gene_policy_path(@project.key), params: params
  end

  # The owner as admin (ADMIN_EMAILS), the only one who may change a public project's gene handling.
  def as_admin
    previous = ENV['ADMIN_EMAILS']
    ENV['ADMIN_EMAILS'] = @owner.email
    yield
  ensure
    previous.nil? ? ENV.delete('ADMIN_EMAILS') : ENV['ADMIN_EMAILS'] = previous
  end

  test 'owner stores the choice and the loom is validated again' do
    validated = []
    sign_in @owner
    ScfairValidationJob.stub(:perform_later, ->(id, *) { validated << id }) do
      post_policy(scfair_gene_policy: 'sum')
    end

    assert_redirected_to project_path(@project, view: 'compliance')
    assert_equal 'sum', @project.reload.scfair_gene_policy
    assert_equal [@project.id], validated
    assert_match(/sum the rows/, flash[:scfair_notice])

    # Same choice again: nothing to validate.
    ScfairValidationJob.stub(:perform_later, ->(*) { flunk 'unchanged choice must not re-validate' }) do
      post_policy(scfair_gene_policy: 'sum')
    end
    assert_equal 'Nothing changed.', flash[:scfair_notice]
  end

  test 'keeping every row can be chosen for a private project' do
    sign_in @owner
    ScfairValidationJob.stub(:perform_later, ->(*) {}) do
      post_policy(scfair_gene_policy: 'keep_all')
    end
    assert_equal 'keep_all', @project.reload.scfair_gene_policy
  end

  test 'keeping every row cannot be chosen for a public project, even by an admin' do
    @project.update_columns(public: true)
    sign_in @owner
    as_admin { post_policy(scfair_gene_policy: 'keep_all') }

    assert_nil @project.reload.scfair_gene_policy
    assert_match(/not scFAIR-compliant/, flash[:scfair_alert])
  end

  test 'an unknown choice is refused' do
    sign_in @owner
    post_policy(scfair_gene_policy: 'mean')

    assert_redirected_to project_path(@project, view: 'compliance')
    assert_nil @project.reload.scfair_gene_policy
    assert_match(/Choose how to handle genes/, flash[:scfair_alert])
  end

  test 'export=1 starts the export of every matrix loom' do
    calls = []
    sign_in @owner
    ScfairValidationJob.stub(:perform_later, ->(*) {}) do
      Basic.stub(:find_or_start_h5ad_export, lambda { |_logger, project, loom_rel, _user_id, **kwargs|
        calls << [project.id, loom_rel, kwargs]
        { run: Struct.new(:id).new(1), h5ad_status: 'pending', error: nil }
      }) do
        post_policy(scfair_gene_policy: 'keep_max', export: '1')
      end
    end

    assert_equal [[@project.id, 'parsing/output.loom', {}]], calls, 'the export uses the saved choice'
    assert_equal 'keep_max', @project.reload.scfair_gene_policy
    assert_match(/H5AD export started for 1 file/, flash[:scfair_notice])
  end

  test 'an export that cannot start is reported' do
    sign_in @owner
    ScfairValidationJob.stub(:perform_later, ->(*) {}) do
      Basic.stub(:find_or_start_h5ad_export, ->(*_args, **_kw) { { run: nil, h5ad_status: 'missing', error: 'no image' } }) do
        post_policy(scfair_gene_policy: 'keep_max', export: '1')
      end
    end

    assert_equal 'parsing/output.h5ad: no image', flash[:scfair_alert]
  end

  test 'a user who cannot edit the project is refused' do
    other = register_for_test_cleanup(
      User.create!(email: "genepol_other_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    sign_in other
    post_policy(scfair_gene_policy: 'sum')

    assert_nil @project.reload.scfair_gene_policy
  end

  test 'export=1 without a choice only exports: no choice stored, no validation' do
    calls = []
    sign_in @owner
    ScfairValidationJob.stub(:perform_later, ->(*) { flunk 'an export alone must not re-validate' }) do
      Basic.stub(:find_or_start_h5ad_export, lambda { |_logger, project, loom_rel, _user_id, **_kwargs|
        calls << [project.id, loom_rel]
        { run: Struct.new(:id).new(1), h5ad_status: 'pending', error: nil }
      }) do
        post_policy(export: '1')
      end
    end

    assert_equal [[@project.id, 'parsing/output.loom']], calls
    assert_nil @project.reload.scfair_gene_policy
    assert_match(/H5AD export started for 1 file/, flash[:scfair_notice])
  end

  def render_compliance_page(run: nil)
    sign_in @owner
    Basic.stub(:latest_h5ad_export_run, ->(*_args, **_kw) { run }) do
      Basic.stub(:run_output_dir, @project_dir.join('export_h5ad', '1')) do
        get project_path(@project.key, view: 'compliance')
      end
    end
    assert_response :success
    response.body
  end

  test 'the box shows the gene choice, every option and the export status of output.h5ad' do
    @project.update!(scfair_gene_policy: 'keep_first')
    run = Struct.new(:id, :status_id, :attrs_json, :error).new(1, 4, { 'gene_policy' => 'keep_first' }.to_json, 'boom')
    body = render_compliance_page(run: run)

    assert_includes body, 'H5AD export'
    refute_includes body, 'scFAIR-compliant H5AD'
    assert_includes body, 'Genes sharing an Ensembl ID or not found in Ensembl'
    assert_match(/value="keep_first"[^>]*checked/, body)
    assert_includes body, 'Keep every row (not scFAIR-compliant)'
    assert_includes body, 'In parsing/output.loom, 2 Ensembl IDs are shared by 5 rows and 3 genes were not found in Ensembl.'
    assert_includes body, 'parsing/output.h5ad'
    refute_includes body, 'output.scfair.h5ad'
    assert_includes body, 'Export failed'
    assert_includes body, 'boom'
  end

  test 'a new choice preselects the default and is marked as not chosen yet' do
    body = render_compliance_page

    assert_includes body, 'not chosen yet'
    assert_match(/name="scfair_gene_policy" value="keep_max"[^>]*checked/, body)
  end

  test 'the box offers no gene choice when every gene has its own Ensembl ID' do
    @gene_index = UNIQUE_GENES
    body = render_compliance_page

    assert_includes body, 'Every gene of this dataset has its own Ensembl ID'
    assert_includes body, 'Export H5AD'
    refute_includes body, 'not chosen yet'
    refute_includes body, 'name="scfair_gene_policy"'
  end

  test 'the box of a public project does not offer keeping every row' do
    @project.update_columns(public: true)
    body = as_admin { render_compliance_page }

    assert_includes body, 'name="scfair_gene_policy"'
    refute_includes body, 'value="keep_all"'
    assert_includes body, 'Keeping every row is not offered'
  end
end
