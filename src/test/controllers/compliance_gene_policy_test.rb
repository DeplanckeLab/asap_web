# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'

# POST /compliance/projects/:id/gene_policy: how the scFAIR H5AD export handles genes sharing an Ensembl ID
# (Scfair::GenePolicy), and with export=1 the scFAIR export of every matrix loom.
class ComplianceGenePolicyTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @owner = register_for_test_cleanup(
      User.create!(email: "genepol_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    @project = create_test_project!(user_id: @owner.id)
    register_for_test_cleanup(
      Annot.create!(project_id: @project.id, user_id: @owner.id, name: '/matrix', dim: 3,
                    filepath: 'parsing/output.loom', nber_rows: 10, nber_cols: 5)
    )
  end

  def post_policy(params)
    post compliance_project_gene_policy_path(@project.key), params: params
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

  test 'an unknown choice is refused' do
    sign_in @owner
    post_policy(scfair_gene_policy: 'mean')

    assert_redirected_to project_path(@project, view: 'compliance')
    assert_nil @project.reload.scfair_gene_policy
    assert_match(/Choose how to handle genes/, flash[:scfair_alert])
  end

  test 'export=1 starts the scFAIR export of every matrix loom' do
    calls = []
    sign_in @owner
    ScfairValidationJob.stub(:perform_later, ->(*) {}) do
      Basic.stub(:find_or_start_h5ad_export, lambda { |_logger, project, loom_rel, _user_id, scfair: false|
        calls << [project.id, loom_rel, scfair]
        { run: Struct.new(:id).new(1), h5ad_status: 'pending', error: nil }
      }) do
        post_policy(scfair_gene_policy: 'keep_max', export: '1')
      end
    end

    assert_equal [[@project.id, 'parsing/output.loom', true]], calls
    assert_match(/scFAIR H5AD export started for 1 file/, flash[:scfair_notice])
  end

  test 'an export that cannot start is reported' do
    sign_in @owner
    ScfairValidationJob.stub(:perform_later, ->(*) {}) do
      Basic.stub(:find_or_start_h5ad_export, ->(*_args, **_kw) { { run: nil, h5ad_status: 'missing', error: 'no image' } }) do
        post_policy(scfair_gene_policy: 'keep_max', export: '1')
      end
    end

    assert_equal 'parsing/output.scfair.h5ad: no image', flash[:scfair_alert]
  end

  test 'a user who cannot edit the project is refused' do
    other = register_for_test_cleanup(
      User.create!(email: "genepol_other_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    sign_in other
    post_policy(scfair_gene_policy: 'sum')

    assert_nil @project.reload.scfair_gene_policy
  end

  test 'the compliance page shows the scFAIR H5AD box with the choice and the export status' do
    project_dir = Pathname.new(ENV.fetch('USER_DATA_DIR')).join(@owner.id.to_s, @project.key)
    FileUtils.mkdir_p(project_dir.join('parsing'))
    File.write(project_dir.join('cxg_validation_result.json'),
               { valid: false, errors: [], warnings: [], validated_at: Time.current.iso8601 }.to_json)
    @project.update!(scfair_gene_policy: 'keep_first')
    run = Struct.new(:id, :status_id, :attrs_json, :error).new(1, 4, { 'scfair_genes' => 'keep_first' }.to_json, 'boom')

    sign_in @owner
    Basic.stub(:latest_h5ad_export_run, ->(_project, _loom_rel, scfair: false) { scfair ? run : nil }) do
      Basic.stub(:run_output_dir, project_dir.join('export_h5ad', '1')) do
        get project_path(@project.key, view: 'compliance')
      end
    end

    assert_response :success
    assert_includes response.body, 'scFAIR-compliant H5AD'
    assert_includes response.body, 'Genes sharing an Ensembl ID'
    assert_match(/value="keep_first"[^>]*checked/, response.body)
    assert_includes response.body, 'parsing/output.scfair.h5ad'
    assert_includes response.body, 'Export failed'
    assert_includes response.body, 'boom'
  ensure
    FileUtils.rm_rf(project_dir) if project_dir
  end

end
