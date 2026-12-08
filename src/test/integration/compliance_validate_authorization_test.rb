# frozen_string_literal: true

require 'test_helper'

# Regression tests: POST /compliance/validate and /compliance/validate_file validated any server
# file path (echoing its metadata) and let anyone queue validation of any project. They were
# replaced by /compliance/file-check (upload or public URL) and have been removed.
class ComplianceValidateAuthorizationTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include ActiveJob::TestHelper

  JSON_HEADERS = { 'HTTP_ACCEPT' => 'application/json' }.freeze

  setup do
    clear_enqueued_jobs
    @owner = register_for_test_cleanup(
      User.create!(email: "cv_owner_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    @project = create_test_project!(user_id: @owner.id, public: false)
  end

  teardown do
    destroy_registered_test_records!
    clear_enqueued_jobs
  end

  test 'the legacy validate endpoints no longer exist' do
    post '/compliance/validate_file', params: { file_path: Rails.root.join('Gemfile').to_s }, headers: JSON_HEADERS
    assert_response :not_found
    refute_includes response.body, 'valid_checks'

    assert_no_enqueued_jobs only: ScfairValidationJob do
      post '/compliance/validate', params: { project_id: @project.id }, headers: JSON_HEADERS
    end
    assert_response :not_found
    refute @project.reload.being_validated
  end

  test 'the compliance page sends guests to the file checker' do
    get compliance_index_path
    assert_response :success
    assert_select "a[href='#{compliance_file_check_path}']"
    assert_select "form[action='/compliance/validate']", 0
  end

  test 'guests cannot queue validation of a project they do not own' do
    assert_no_enqueued_jobs only: ScfairValidationJob do
      post compliance_project_validate_path(@project.key), headers: JSON_HEADERS
    end
    assert_response :forbidden
    refute @project.reload.being_validated
  end

  test 'guests can queue validation of their own sandbox project' do
    get compliance_index_path
    sandbox = create_test_project!(key: session[:sandbox], sandbox: true, user_id: nil, public: false)

    post compliance_project_validate_path(sandbox.key), headers: JSON_HEADERS
    # Authorized: the action runs (this test project has no loom file, so it reports that).
    assert_response :success
    assert_equal sandbox.id, JSON.parse(response.body)['project_id']
  end
end
