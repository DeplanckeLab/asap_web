# frozen_string_literal: true

require 'test_helper'
require 'tmpdir'
require 'fileutils'

class ComplianceResultDownloadTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  include Devise::Test::IntegrationHelpers

  setup do
    clear_enqueued_jobs
    clear_performed_jobs

    @tmp_root = Dir.mktmpdir('compliance-result-download')
    @previous_user_data_dir = ENV['USER_DATA_DIR']
    @previous_upload_data_dir = ENV['UPLOAD_DATA_DIR']
    ENV['USER_DATA_DIR'] = File.join(@tmp_root, 'projects')
    ENV['UPLOAD_DATA_DIR'] = File.join(@tmp_root, 'fus')
    FileUtils.mkdir_p(ENV['USER_DATA_DIR'])
    FileUtils.mkdir_p(ENV['UPLOAD_DATA_DIR'])

    @user = register_for_test_cleanup(
      User.create!(email: "crd_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
  end

  teardown do
    destroy_registered_test_records!
    ENV['USER_DATA_DIR'] = @previous_user_data_dir
    ENV['UPLOAD_DATA_DIR'] = @previous_upload_data_dir
    FileUtils.rm_rf(@tmp_root) if @tmp_root.present?
    clear_enqueued_jobs
    clear_performed_jobs
  end

  test 'public project compliance result is downloadable as JSON' do
    project = create_test_project!(
      user_id: @user.id,
      public: true,
      public_id: (Project.maximum(:public_id) || 0) + 1,
      input_filename: 'input_file.loom'
    )
    write_project_validation_result!(project, valid: true, schema_version: '7.1.0')

    get compliance_project_result_path(project.key, format: :json)
    assert_response :success

    body = JSON.parse(response.body)
    assert_equal project.key, body['project_key']
    assert_equal project.public_id, body['public_id']
    assert_equal true, body['public']
    assert_equal true, body.dig('result', 'valid')
    assert_equal '7.1.0', body.dig('result', 'schema_version')
  end

  test 'private project compliance result JSON is forbidden' do
    project = create_test_project!(
      user_id: @user.id,
      public: false,
      input_filename: 'input_file.loom'
    )
    write_project_validation_result!(project, valid: false, schema_version: '7.1.0')

    get compliance_project_result_path(project.key, format: :json)
    assert_response :forbidden
    body = JSON.parse(response.body)
    assert_match(/public projects/i, body['error'])
  end

  test 'standalone check lookup by source_url returns latest result' do
    url = "https://example.com/datasets/#{SecureRandom.hex(4)}.h5ad"
    older = register_for_test_cleanup(
      StandaloneComplianceCheckRecorder.record_completed!(
        task_id: SecureRandom.uuid,
        result: {
          valid: false,
          format: 'h5ad',
          schema_id: 'scfair_7_1_0',
          schema_version: '7.1.0',
          validated_at: 2.days.ago.iso8601,
          errors: [{ field: 'obs/assay', message: 'missing' }],
          warnings: [],
          valid_checks: [],
          summary: { errors_count: 1 }
        },
        filename: 'dataset.h5ad',
        schema_id: 'scfair_7_1_0',
        source_url: url,
        admin_run: true
      )
    )
    newer = register_for_test_cleanup(
      StandaloneComplianceCheckRecorder.record_completed!(
        task_id: SecureRandom.uuid,
        result: {
          valid: true,
          format: 'h5ad',
          schema_id: 'scfair_7_1_0',
          schema_version: '7.1.0',
          validated_at: Time.current.iso8601,
          errors: [],
          warnings: [],
          valid_checks: [{ field: 'obs/assay', message: 'ok' }],
          summary: { errors_count: 0 }
        },
        filename: 'dataset.h5ad',
        schema_id: 'scfair_7_1_0',
        source_url: url,
        admin_run: true
      )
    )

    get compliance_checks_lookup_path, params: { source_url: url }
    assert_response :success

    body = JSON.parse(response.body)
    assert_equal newer.id, body['id']
    assert_equal url, body['source_url']
    assert_equal 'dataset.h5ad', body['filename']
    assert_equal true, body['passed']
    assert_equal true, body.dig('result', 'valid')
    refute_equal older.id, body['id']
  end

  test 'API standalone check lookup by source_url returns latest result' do
    url = "https://example.com/datasets/#{SecureRandom.hex(4)}.h5ad"
    check = register_for_test_cleanup(
      StandaloneComplianceCheckRecorder.record_completed!(
        task_id: SecureRandom.uuid,
        result: {
          valid: true,
          format: 'h5ad',
          schema_id: 'scfair_7_1_0',
          schema_version: '7.1.0',
          validated_at: Time.current.iso8601,
          errors: [],
          warnings: [],
          valid_checks: [{ field: 'obs/assay', message: 'ok' }],
          summary: { errors_count: 0 }
        },
        filename: 'dataset.h5ad',
        schema_id: 'scfair_7_1_0',
        source_url: url,
        admin_run: true
      )
    )

    get '/api/compliance/checks', params: { source_url: url }
    assert_response :success

    body = JSON.parse(response.body)
    assert_equal check.id, body['id']
    assert_equal url, body['source_url']
    assert_equal true, body['passed']
    assert_equal true, body.dig('result', 'valid')
  end

  test 'API standalone check lookup requires source_url' do
    get '/api/compliance/checks', params: { filename: 'dataset.h5ad' }
    assert_response :unprocessable_entity
    body = JSON.parse(response.body)
    assert_match(/source_url/i, body['error'])
  end

  test 'API standalone check lookup without results queues validation' do
    upload_type_id = UploadType.id_for('compliance_file_check')
    skip 'compliance_file_check upload type missing' if upload_type_id.blank?

    url = "https://example.com/datasets/#{SecureRandom.hex(4)}.h5ad"

    assert_enqueued_with(job: IsolatedComplianceUrlDownloadJob) do
      get '/api/compliance/checks', params: { source_url: url }
    end
    assert_response :accepted

    body = JSON.parse(response.body)
    assert_equal url, body['source_url']
    assert_equal 'downloading', body['status']
    assert body['task_id'].present?
    assert_equal "/compliance/file-check/#{body['task_id']}/status", body['status_url']

    fu = Fu.find_by(id: body['fu_id'])
    assert fu
    register_for_test_cleanup(fu)
    assert_equal url, fu.url
    assert_equal 'downloading', fu.status
  end

  test 'API standalone check recheck queues a new validation even when results exist' do
    upload_type_id = UploadType.id_for('compliance_file_check')
    skip 'compliance_file_check upload type missing' if upload_type_id.blank?

    url = "https://example.com/datasets/#{SecureRandom.hex(4)}.h5ad"
    register_for_test_cleanup(
      StandaloneComplianceCheckRecorder.record_completed!(
        task_id: SecureRandom.uuid,
        result: {
          valid: true,
          format: 'h5ad',
          schema_id: 'scfair_7_1_0',
          schema_version: '7.1.0',
          validated_at: Time.current.iso8601,
          errors: [],
          warnings: [],
          valid_checks: [],
          summary: { errors_count: 0 }
        },
        filename: 'dataset.h5ad',
        schema_id: 'scfair_7_1_0',
        source_url: url,
        admin_run: true
      )
    )

    assert_enqueued_with(job: IsolatedComplianceUrlDownloadJob) do
      get '/api/compliance/checks', params: { source_url: url, recheck: 1 }
    end
    assert_response :accepted

    body = JSON.parse(response.body)
    assert_equal url, body['source_url']
    assert_equal 'downloading', body['status']
    fu = Fu.find_by(id: body['fu_id'])
    assert fu
    register_for_test_cleanup(fu)
  end

  def record_lookup_check!(filename:, admin_run: false, user_id: nil, sandbox_key: nil, source_url: nil)
    register_for_test_cleanup(
      StandaloneComplianceCheckRecorder.record_completed!(
        task_id: SecureRandom.uuid,
        result: {
          valid: true, format: 'loom', schema_id: 'scfair_7_1_0', schema_version: '7.1.0',
          validated_at: Time.current.iso8601, errors: [], warnings: [], valid_checks: [], summary: { errors_count: 0 }
        },
        filename: filename,
        schema_id: 'scfair_7_1_0',
        source_url: source_url || "https://example.com/#{SecureRandom.hex(4)}/#{filename}",
        admin_run: admin_run,
        user_id: user_id,
        sandbox_key: sandbox_key
      )
    )
  end

  # Maintainer's decision (release review A2): a lookup by file name returns only the asker's own checks, so another
  # user's file name gives a 404 instead of its report (facet metadata with donor IDs and cell counts).
  test 'a lookup by file name returns the signed-in user its own check, and 404 to another user or a guest' do
    filename = "unique_#{SecureRandom.hex(4)}.loom"
    check = record_lookup_check!(filename: filename, user_id: @user.id)

    get compliance_checks_lookup_path, params: { filename: filename }
    assert_response :not_found, 'A guest does not get a user check by file name'

    other = register_for_test_cleanup(User.create!(email: "crd_#{SecureRandom.hex(4)}@example.com", password: 'password1234'))
    sign_in other
    get compliance_checks_lookup_path, params: { filename: filename }
    assert_response :not_found, "Another user does not get it"

    sign_in @user
    get compliance_checks_lookup_path, params: { filename: filename }
    assert_response :success
    body = JSON.parse(response.body)
    assert_equal [check.id, filename], body.values_at('id', 'filename')
  end

  test 'a lookup by file name returns a guest the checks of its own browser session only' do
    filename = "unique_#{SecureRandom.hex(4)}.h5ad"
    get compliance_checks_lookup_path, params: { filename: filename }
    assert_response :not_found
    sandbox = session[:sandbox]
    assert sandbox.present?
    check = record_lookup_check!(filename: filename, sandbox_key: sandbox)

    get compliance_checks_lookup_path, params: { filename: filename }
    assert_response :success
    assert_equal check.id, JSON.parse(response.body)['id']

    other_guest = open_session
    other_guest.get compliance_checks_lookup_path, params: { filename: filename }
    assert_equal 404, other_guest.response.status, 'Another guest session does not get it'
    refute_equal sandbox, other_guest.session[:sandbox]

    sign_in @user
    get compliance_checks_lookup_path, params: { filename: filename }
    assert_response :not_found, 'A signed-in user does not get a guest check'
  end

  test 'the sandbox key of a guest check comes from its upload' do
    fu = register_for_test_cleanup(Fu.create!(name: 'g.h5ad', upload_file_name: 'input_file.h5ad', upload_file_size: 1,
                                              status: 'validated', user_id: nil, project_key: 'guest-sandbox-key'))
    check = StandaloneComplianceCheckRecorder.record_failed!(task_id: SecureRandom.uuid, error_message: 'x',
                                                             filename: 'g.h5ad', fu_id: fu.id)
    register_for_test_cleanup(check)
    assert_equal 'guest-sandbox-key', check.sandbox_key
    signed_in = register_for_test_cleanup(
      StandaloneComplianceCheckRecorder.record_failed!(task_id: SecureRandom.uuid, error_message: 'x', filename: 'g.h5ad',
                                                       fu_id: fu.id, user_id: @user.id)
    )
    assert_nil signed_in.sandbox_key, 'A signed-in check is found by its user'
  end

  test 'admin catalog checks stay public by file name, and any check by source URL' do
    filename = "unique_#{SecureRandom.hex(4)}.h5ad"
    catalog = record_lookup_check!(filename: filename, admin_run: true)
    get compliance_checks_lookup_path, params: { filename: filename }
    assert_response :success
    assert_equal catalog.id, JSON.parse(response.body)['id']

    user_check = record_lookup_check!(filename: "user_#{filename}", user_id: @user.id,
                                      source_url: "https://example.com/#{SecureRandom.hex(4)}/data.h5ad")
    get compliance_checks_lookup_path, params: { source_url: user_check.source_url }
    assert_response :success
    assert_equal user_check.id, JSON.parse(response.body)['id']
    get compliance_checks_lookup_path, params: { source_url: user_check.source_url, filename: user_check.filename }
    assert_response :success, 'A lookup with the URL is public'
  end

  test 'standalone check lookup requires source_url or filename' do
    get compliance_checks_lookup_path
    assert_response :unprocessable_entity
  end

  private

  def write_project_validation_result!(project, valid:, schema_version:)
    dir = File.join(ENV.fetch('USER_DATA_DIR'), project.user_id.to_s, project.key)
    FileUtils.mkdir_p(dir)
    payload = {
      valid: valid,
      schema_version: schema_version,
      schema_id: 'scfair_7_1_0',
      validated_at: Time.current.iso8601,
      errors: [],
      warnings: [],
      valid_checks: [],
      summary: { errors_count: 0, warnings_count: 0 }
    }
    File.write(File.join(dir, 'cxg_validation_result.json'), payload.to_json)
  end

  test 'API lookup with include=metadata returns the facet block' do
    url = "https://example.com/datasets/#{SecureRandom.hex(4)}.h5ad"
    facet_metadata = {
      'version' => 1, 'format' => 'h5ad', 'n_obs' => 10, 'n_vars' => 5,
      'facets' => { 'cell_type' => [{ 'id' => 'CL:0000236', 'label' => 'B cell', 'n_cells' => 10 }] }
    }
    check = register_for_test_cleanup(
      StandaloneComplianceCheckRecorder.record_completed!(
        task_id: SecureRandom.uuid,
        result: {
          valid: true, format: 'h5ad', schema_id: 'scfair_7_1_0', validated_at: Time.current.iso8601,
          errors: [], warnings: [], valid_checks: [], summary: { errors_count: 0 },
          facet_metadata: facet_metadata
        },
        filename: 'dataset.h5ad',
        schema_id: 'scfair_7_1_0',
        source_url: url,
        admin_run: true
      )
    )

    get '/api/compliance/checks', params: { source_url: url }
    assert_response :success
    body = JSON.parse(response.body)
    assert_equal true, body['metadata_available']
    refute body.key?('metadata')
    # The cell counts are part of the output JSON even without include=metadata.
    assert_equal facet_metadata, body['result']['facet_metadata']

    get '/api/compliance/checks', params: { source_url: url, include: 'metadata' }
    assert_response :success
    body = JSON.parse(response.body)
    assert_equal check.id, body['id']
    assert_equal facet_metadata, body['metadata']
  end

  test 'API lookup with include=metadata re-validates a check recorded without metadata' do
    upload_type_id = UploadType.id_for('compliance_file_check')
    skip 'compliance_file_check upload type missing' if upload_type_id.blank?

    url = "https://example.com/datasets/#{SecureRandom.hex(4)}.h5ad"
    register_for_test_cleanup(
      StandaloneComplianceCheckRecorder.record_completed!(
        task_id: SecureRandom.uuid,
        result: {
          valid: true, format: 'h5ad', schema_id: 'scfair_7_1_0', validated_at: Time.current.iso8601,
          errors: [], warnings: [], valid_checks: [], summary: { errors_count: 0 }
        },
        filename: 'dataset.h5ad',
        schema_id: 'scfair_7_1_0',
        source_url: url,
        admin_run: true
      )
    )

    get '/api/compliance/checks', params: { source_url: url }
    assert_response :success
    assert_equal false, JSON.parse(response.body)['metadata_available']

    assert_enqueued_with(job: IsolatedComplianceUrlDownloadJob) do
      get '/api/compliance/checks', params: { source_url: url, include: 'metadata' }
    end
    assert_response :accepted
    body = JSON.parse(response.body)
    fu = Fu.find_by(id: body['fu_id'])
    assert fu
    register_for_test_cleanup(fu)

    # A second call while the download runs reports the same in-progress task.
    assert_no_enqueued_jobs(only: IsolatedComplianceUrlDownloadJob) do
      get '/api/compliance/checks', params: { source_url: url, include: 'metadata' }
    end
    assert_response :accepted
    assert_equal body['task_id'], JSON.parse(response.body)['task_id']
  end
end
