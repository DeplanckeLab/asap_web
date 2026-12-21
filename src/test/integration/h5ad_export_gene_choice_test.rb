# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'

# The gene choice of the H5AD export (one output.h5ad per loom) from the Loom/H5AD downloads window
# (get_loom_files_json, export_h5ad) and from the publication switch (toggle_public).
class H5adExportGeneChoiceTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include ActiveJob::TestHelper

  UNIQUE_GENES = { 'n_genes' => 3, 'n_repeated_ids' => 0, 'n_repeated_rows' => 0, 'n_unknown' => 0 }.freeze
  REPEATED_GENES = { 'n_genes' => 100, 'n_repeated_ids' => 2, 'n_repeated_rows' => 5, 'n_unknown' => 3 }.freeze
  LOOM = 'parsing/output.loom'

  setup do
    @owner = register_for_test_cleanup(
      User.create!(email: "genechoice_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    @project = create_test_project!(user_id: @owner.id, input_filename: 'input_file.loom', public: false)
    parsing = Step.find_by(name: 'parsing') || Step.order(:id).first
    run = register_for_test_cleanup(
      Run.create!(project_id: @project.id, step_id: parsing.id, status_id: 3, user_id: @owner.id,
                  attrs_json: '{}', command_json: '{}')
    )
    register_for_test_cleanup(
      Annot.create!(project_id: @project.id, user_id: @owner.id, run_id: run.id, name: '/matrix', dim: 3,
                    filepath: LOOM, nber_rows: 10, nber_cols: 5)
    )
    @project_dir = Pathname.new(ENV.fetch('USER_DATA_DIR')).join(@owner.id.to_s, @project.key)
    FileUtils.mkdir_p(@project_dir.join('parsing'))
    File.write(@project_dir.join(LOOM), 'loom-bytes')

    @gene_index = REPEATED_GENES
    test_case = self
    @original_loom_gene_index = Basic.method(:loom_gene_index)
    Basic.define_singleton_method(:loom_gene_index) { |_project, _loom_rel| test_case.instance_variable_get(:@gene_index) }
  end

  teardown do
    Basic.define_singleton_method(:loom_gene_index, @original_loom_gene_index) if @original_loom_gene_index
    FileUtils.rm_rf(@project_dir) if @project_dir
  end

  def loom_files
    get get_loom_files_json_project_path(@project.key), as: :json
    assert_response :success
    JSON.parse(response.body)
  end

  # Records the export calls; returns [calls, response JSON].
  def post_export(params, result: { run: nil, h5ad_status: 'pending', error: nil })
    calls = []
    ScfairValidationJob.stub(:perform_later, ->(*) {}) do
      Basic.stub(:find_or_start_h5ad_export, lambda { |_logger, _project, loom_rel, _user_id, **kwargs|
        calls << [loom_rel, kwargs]
        result
      }) do
        post export_h5ad_project_path(@project.key), params: { input_loom: LOOM }.merge(params), as: :json
      end
    end
    [calls, JSON.parse(response.body)]
  end

  def visitor
    register_for_test_cleanup(
      User.create!(email: "genechoice_visitor_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
  end

  test 'the downloads list says which loom needs a gene choice and offers every option to the owner' do
    sign_in @owner
    body = loom_files
    item = body['files'].find { |f| f['name'] == LOOM }

    assert item['gene_choice_needed']
    assert_equal 2, item.dig('gene_index', 'n_repeated_ids')
    refute item.key?('url_scfair_h5ad'), 'no second export any more'
    assert body.dig('gene_policy', 'can_choose')
    assert_equal %w[keep_max sum keep_first keep_all], body.dig('gene_policy', 'policies').map { |p| p['key'] }
    refute body.dig('gene_policy', 'policies').find { |p| p['key'] == 'keep_all' }['compliant']

    @gene_index = UNIQUE_GENES
    item = loom_files['files'].find { |f| f['name'] == LOOM }
    refute item['gene_choice_needed']
    assert_nil item['gene_index']
  end

  test 'the owner exports with the chosen gene handling, which is saved on the project' do
    sign_in @owner
    calls, = post_export({ gene_policy: 'sum' })

    assert_response :success
    assert_equal [[LOOM, { gene_policy: 'sum', default_policy: false }]], calls
    assert_equal 'sum', @project.reload.scfair_gene_policy
  end

  test 'an export that needs a gene choice says so' do
    sign_in @owner
    _calls, body = post_export({}, result: { run: nil, h5ad_status: 'missing', needs_gene_policy: true, error: 'choose' })

    assert_response :unprocessable_entity
    assert body['needs_gene_policy']
  end

  test 'a visitor of a public project exports with the saved choice or the default, never their own' do
    @project.update_columns(public: true)
    sign_in visitor
    body = loom_files
    refute body.dig('gene_policy', 'can_choose')

    calls, = post_export({ gene_policy: 'keep_all' })
    assert_response :success
    assert_equal [[LOOM, { gene_policy: nil, default_policy: true }]], calls
    assert_nil @project.reload.scfair_gene_policy
  end

  test 'keeping every row is not offered, nor accepted, for a public project' do
    @project.update_columns(public: true)
    previous = ENV['ADMIN_EMAILS']
    ENV['ADMIN_EMAILS'] = @owner.email
    sign_in @owner
    body = loom_files
    assert body.dig('gene_policy', 'can_choose')
    refute_includes body.dig('gene_policy', 'policies').map { |p| p['key'] }, 'keep_all'

    calls, = post_export({ gene_policy: 'keep_all' })
    assert_response :unprocessable_entity
    assert_empty calls
    assert_nil @project.reload.scfair_gene_policy
  ensure
    previous.nil? ? ENV.delete('ADMIN_EMAILS') : ENV['ADMIN_EMAILS'] = previous
  end

  def with_publishable
    original = Project.instance_method(:can_be_public?)
    Project.define_method(:can_be_public?) { [true, nil] }
    yield
  ensure
    Project.define_method(:can_be_public?, original)
  end

  test 'publication needs a gene choice keeping one row per Ensembl ID' do
    sign_in @owner
    with_publishable do
      post toggle_public_project_path(@project), params: { public: true }, as: :json
      assert_response :unprocessable_entity
      assert JSON.parse(response.body)['needs_gene_policy']

      post toggle_public_project_path(@project), params: { public: true, gene_policy: 'keep_all' }, as: :json
      assert_response :unprocessable_entity
      assert_match(/not scFAIR-compliant/, JSON.parse(response.body)['error'])
      refute @project.reload.publishing?

      assert_enqueued_with(job: StartProjectPublicationJob) do
        post toggle_public_project_path(@project), params: { public: true, gene_policy: 'keep_first' }, as: :json
      end
      assert_response :success
    end
    assert_equal 'keep_first', @project.reload.scfair_gene_policy
    assert @project.publishing?
  end

  test 'publication of a dataset without genes to reduce needs no choice' do
    @gene_index = UNIQUE_GENES
    sign_in @owner
    with_publishable do
      assert_enqueued_with(job: StartProjectPublicationJob) do
        post toggle_public_project_path(@project), params: { public: true }, as: :json
      end
    end
    assert_response :success
  end

  test 'the settings page offers only the compliant gene choices next to the publication switch' do
    sign_in @owner
    get project_path(@project.key, view: 'settings')
    assert_response :success
    assert_includes response.body, 'name="publication_gene_policy"'
    assert_match(/name="publication_gene_policy" value="keep_max"[^>]*checked/m, response.body)
    refute_includes response.body, 'name="publication_gene_policy" value="keep_all"'
  end
end
