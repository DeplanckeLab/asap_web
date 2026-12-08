# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'
require 'ostruct'

# Regression tests: /compliance/validate and /compliance/validate_file used to validate any server
# file path (and echo its metadata) and let anyone queue validation of any project.
class ComplianceValidateAuthorizationTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include ActiveJob::TestHelper

  JSON_HEADERS = { 'HTTP_ACCEPT' => 'application/json' }.freeze

  setup do
    clear_enqueued_jobs
    @owner = register_for_test_cleanup(
      User.create!(email: "cv_owner_#{SecureRandom.hex(4)}@example.com", password: 'password123')
    )
    @attacker = register_for_test_cleanup(
      User.create!(email: "cv_attacker_#{SecureRandom.hex(4)}@example.com", password: 'password123')
    )
    @project = create_test_project!(user_id: @owner.id, public: false)
    @validator_calls = 0
  end

  teardown do
    destroy_registered_test_records!
    clear_enqueued_jobs
  end

  def fake_result
    OpenStruct.new(valid?: true, schema_version: '7.1.0', validated_at: Time.current.iso8601,
                   errors: [], warnings: [], info: [], valid_checks: [], check_groups: [])
  end

  def with_fake_validator(&)
    validator = lambda do |*_args, **_kwargs|
      @validator_calls += 1
      fake_result
    end
    CompliancePipeline.stub(:validate_loom_file, validator, &)
  end

  def loom_upload
    path = Rails.root.join('tmp', "cv_test_#{SecureRandom.hex(4)}.loom")
    File.binwrite(path, 'not-really-a-loom')
    Rack::Test::UploadedFile.new(path.to_s, 'application/octet-stream', true, original_filename: 'sample.loom')
  end

  test 'anonymous users cannot use validate_file' do
    with_fake_validator do
      post compliance_validate_file_path, params: { file_path: Rails.root.join('Gemfile').to_s }, headers: JSON_HEADERS
    end
    assert_response :unauthorized
    assert_equal 0, @validator_calls
  end

  test 'validate_file refuses server paths, even for signed-in users' do
    sign_in @attacker
    project_file = Rails.root.join('Gemfile').to_s
    with_fake_validator do
      post compliance_validate_file_path, params: { file_path: project_file }, headers: JSON_HEADERS
    end
    assert_response :unprocessable_entity
    assert_equal 0, @validator_calls
    refute_includes response.body, project_file
  end

  test 'validate refuses server paths' do
    sign_in @attacker
    with_fake_validator do
      post compliance_validate_path,
           params: { file_path: "#{ENV.fetch('USER_DATA_DIR', '/data/asap2/projects')}/../../../etc/passwd" },
           headers: JSON_HEADERS
    end
    assert_response :unprocessable_entity
    assert_equal 0, @validator_calls
  end

  test 'validate_file validates an uploaded loom file' do
    sign_in @attacker
    with_fake_validator do
      post compliance_validate_file_path, params: { file: loom_upload }, headers: JSON_HEADERS
    end
    assert_response :success
    body = JSON.parse(response.body)
    assert_equal true, body['valid']
    assert_equal 'sample.loom', body['filename']
    assert body.key?('summary')
    assert_equal 1, @validator_calls
  end

  test 'validate_file refuses non-loom uploads' do
    sign_in @attacker
    upload = loom_upload
    upload.instance_variable_set(:@original_filename, 'sample.h5ad')
    with_fake_validator { post compliance_validate_file_path, params: { file: upload }, headers: JSON_HEADERS }
    assert_response :unprocessable_entity
    assert_equal 0, @validator_calls
  end

  test 'anonymous users cannot queue validation of a project' do
    assert_no_enqueued_jobs only: ScfairValidationJob do
      post compliance_validate_path, params: { project_id: @project.id }, headers: JSON_HEADERS
    end
    assert_response :unauthorized
    refute @project.reload.being_validated
  end

  test 'other users cannot queue validation of a project' do
    sign_in @attacker
    assert_no_enqueued_jobs only: ScfairValidationJob do
      post compliance_validate_path, params: { project_id: @project.key }, headers: JSON_HEADERS
    end
    assert_response :forbidden
    refute @project.reload.being_validated
  end

  test 'the owner can queue validation of the project' do
    sign_in @owner
    assert_enqueued_with(job: ScfairValidationJob, args: [@project.id]) do
      post compliance_validate_path, params: { project_id: @project.id }, headers: JSON_HEADERS
    end
    assert_response :success
  end
end
