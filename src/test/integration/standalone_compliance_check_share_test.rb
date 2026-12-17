# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'

# A user-submitted standalone scFAIR check is private (owner and admins). Its owner can create a share link,
# /compliance/shared/:token, that anyone can open read-only, without the dataset or fragments file URLs.
class StandaloneComplianceCheckShareTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  JSON_HEADERS = { 'HTTP_ACCEPT' => 'application/json' }.freeze
  SOURCE_URL = 'https://bucket.example.com/private/data.h5ad?X-Amz-Signature=secret123'
  FRAGMENTS_URL = 'https://bucket.example.com/private/frags.tsv.bgz?sig=fragsecret'

  setup do
    @owner = register_for_test_cleanup(
      User.create!(email: "scs_owner_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    @other = register_for_test_cleanup(
      User.create!(email: "scs_other_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
  end

  teardown do
    destroy_registered_test_records!
  end

  test 'the owner creates a share link that anyone can open, with the dataset URLs hidden' do
    check = record_check!(user_id: @owner.id)

    sign_in @owner
    get standalone_compliance_check_path(check)
    assert_response :success
    assert_includes response.body, 'Create share link'

    post share_standalone_compliance_check_path(check), headers: JSON_HEADERS
    assert_response :success
    share_url = JSON.parse(response.body)['share_url']
    token = check.reload.share_token
    assert token.present?
    assert_operator token.length, :>=, 32
    assert share_url.end_with?("/compliance/shared/#{token}")

    # Sharing again returns the same link.
    post share_standalone_compliance_check_path(check), headers: JSON_HEADERS
    assert_equal share_url, JSON.parse(response.body)['share_url']

    sign_out @owner
    get shared_standalone_compliance_check_path(token: token)
    assert_response :success
    assert_includes response.body, 'Shared scFAIR validation result'
    assert_includes response.body, 'data.h5ad'
    refute_includes response.body, 'secret123'
    refute_includes response.body, 'fragsecret'
    refute_includes response.body, @owner.email
    refute_includes response.body, 'Create share link'
    assert_includes response.body, 'noindex'
    assert_equal 'noindex, nofollow', response.headers['X-Robots-Tag']

    # Revoked: the old link is gone.
    sign_in @owner
    delete share_standalone_compliance_check_path(check), headers: JSON_HEADERS
    assert_response :success
    assert_nil check.reload.share_token
    sign_out @owner
    get shared_standalone_compliance_check_path(token: token)
    assert_response :not_found
  end

  test 'a share link is returned only once it is stored, even when update! would drop the column' do
    check = record_check!(user_id: @owner.id)
    sign_in @owner

    # A worker whose model was loaded before the share_token column existed leaves it out of UPDATE statements.
    StandaloneComplianceCheck.stub(:column_names, StandaloneComplianceCheck.column_names - ['share_token']) do
      post share_standalone_compliance_check_path(check), headers: JSON_HEADERS
    end
    assert_response :success
    token = JSON.parse(response.body)['share_url'].to_s.split('/').last
    assert_equal token, check.reload.share_token

    sign_out @owner
    get shared_standalone_compliance_check_path(token: token)
    assert_response :success
  end

  test 'a failed check shares its error with the URLs hidden' do
    check = register_for_test_cleanup(StandaloneComplianceCheckRecorder.record_failed!(
      task_id: SecureRandom.uuid, error_message: "Download failed: #{SOURCE_URL} returned 403",
      filename: 'data.h5ad', user_id: @owner.id, source_url: SOURCE_URL
    ))
    token = check.ensure_share_token!

    get shared_standalone_compliance_check_path(token: token)
    assert_response :success
    assert_includes response.body, 'Download failed: [URL hidden] returned 403'
    refute_includes response.body, 'secret123'
  end

  test 'another user, a guest or a wrong token cannot see or share the check' do
    check = record_check!(user_id: @owner.id)

    post share_standalone_compliance_check_path(check), headers: JSON_HEADERS
    assert_response :forbidden

    sign_in @other
    post share_standalone_compliance_check_path(check), headers: JSON_HEADERS
    assert_response :forbidden
    get standalone_compliance_check_path(check)
    assert_response :redirect
    assert_nil check.reload.share_token

    get shared_standalone_compliance_check_path(token: SecureRandom.urlsafe_base64(24))
    assert_response :not_found
    get shared_standalone_compliance_check_path(token: '')
    assert_response :not_found
  end

  test 'a guest shares the check run in the same browser session only' do
    get compliance_file_check_path
    sandbox_key = session[:sandbox]
    skip 'no guest sandbox session' if sandbox_key.blank?

    own = record_check!(user_id: nil, sandbox_key: sandbox_key)
    foreign = record_check!(user_id: nil, sandbox_key: "other#{SecureRandom.hex(4)}")

    get standalone_compliance_check_path(own)
    assert_response :success
    post share_standalone_compliance_check_path(own), headers: JSON_HEADERS
    assert_response :success
    assert own.reload.shared?

    post share_standalone_compliance_check_path(foreign), headers: JSON_HEADERS
    assert_response :forbidden
  end

  private

  def record_check!(user_id:, sandbox_key: nil)
    register_for_test_cleanup(StandaloneComplianceCheckRecorder.record_completed!(
      task_id: SecureRandom.uuid,
      result: {
        valid: false,
        format: 'h5ad',
        schema_id: 'scfair_7_1_0',
        validated_at: Time.current.iso8601,
        errors: [{ 'message' => "obs column missing in #{SOURCE_URL}" }],
        warnings: [],
        valid_checks: [],
        summary: { errors_count: 1, warnings_count: 0 }
      },
      filename: 'data.h5ad',
      schema_id: 'scfair_7_1_0',
      user_id: user_id,
      source_url: SOURCE_URL,
      fragments: { url: FRAGMENTS_URL, filename: 'frags.tsv.bgz' },
      sandbox_key: sandbox_key
    ))
  end
end
