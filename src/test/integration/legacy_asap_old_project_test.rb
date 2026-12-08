# frozen_string_literal: true

require 'test_helper'

# ASAP v1 projects (version_id <= 3) only exist here as records; their data is on asap-old.
class LegacyAsapOldProjectTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @user = register_for_test_cleanup(
      User.create!(email: "legacy_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    @project = create_test_project!(user_id: @user.id, version_id: 3, public: true)
    @project.update_archive_metadata!(archive_status_id: 3, disk_size_archived: nil)
    sign_in @user
  end

  test 'show redirects to asap-old without touching the archive status' do
    get project_path(@project)

    assert_redirected_to "https://asap-old.epfl.ch/projects/#{@project.key}"
    @project.reload
    assert_equal 3, @project.archive_status_id
    assert_nil @project.disk_size_archived
  end

  test 'project_data_files explains that a v1 project has no data files' do
    get "/api/projects/#{@project.key}/project_data_files", as: :json

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal [], body['data_files']
    assert_equal true, body['legacy_asap_old']
    assert_equal "https://asap-old.epfl.ch/projects/#{@project.key}", body['asap_old_url']
  end
end
