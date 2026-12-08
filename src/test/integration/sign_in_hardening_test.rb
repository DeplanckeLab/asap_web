# frozen_string_literal: true

require 'test_helper'

# Minimum password length and per-IP limit on sign-in attempts.
class SignInHardeningTest < ActionDispatch::IntegrationTest
  setup do
    @user = register_for_test_cleanup(
      User.create!(email: "signin_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    @ip = "198.51.100.#{rand(1..250)}"
    Users::SessionsController.attempts_store = ActiveSupport::Cache::MemoryStore.new
  end

  teardown do
    Users::SessionsController.attempts_store = nil
    destroy_registered_test_records!
  end

  test 'passwords shorter than 12 characters are refused' do
    user = User.new(email: "short_#{SecureRandom.hex(4)}@example.com", password: 'abcdefghijk')
    refute user.valid?
    assert user.errors[:password].any? { |m| m.include?('12') }
    assert User.new(email: "long_#{SecureRandom.hex(4)}@example.com", password: 'abcdefghijkl').valid?
  end

  test 'sign-in attempts are limited per client address' do
    limit = Users::SessionsController.attempt_limit
    limit.times do
      post user_session_path, params: { user: { email: @user.email, password: 'wrong-password' } },
                              headers: { 'HTTP_X_REAL_IP' => @ip }
      assert_response :unprocessable_entity
    end

    # Over the limit, even the right password is not checked.
    post user_session_path, params: { user: { email: @user.email, password: 'password1234' } },
                            headers: { 'HTTP_X_REAL_IP' => @ip }
    assert_redirected_to new_user_session_path
    assert_match(/Too many sign-in attempts/, flash[:alert])
    assert response.headers['Retry-After'].to_i.positive?

    # Another address is not affected.
    post user_session_path, params: { user: { email: @user.email, password: 'password1234' } },
                            headers: { 'HTTP_X_REAL_IP' => '198.51.100.251' }
    assert_response :see_other
    assert_redirected_to root_path
  end
end
