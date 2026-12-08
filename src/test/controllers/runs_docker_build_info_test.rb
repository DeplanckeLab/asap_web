# frozen_string_literal: true

require 'test_helper'

# The run panel tells which Docker build the run executed in.
class RunsDockerBuildInfoTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  test 'the run panel shows the Docker build of the run' do
    owner = register_for_test_cleanup(
      User.create!(email: "run_build_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    image = register_for_test_cleanup(
      DockerImage.create!(name: 'test/asap_run_panel', tag: 'v8', full_name: 'test/asap_run_panel:v8', runtime_tag: 'v8.8')
    )
    digest = "sha256:#{SecureRandom.hex(32)}"
    build = register_for_test_cleanup(DockerBuild.create!(docker_image: image, tag: 'v8.8', digest: digest))
    project = create_test_project!(user_id: owner.id, public: false, version_id: Version.order(id: :desc).first&.id)
    step = Step.find_by(name: 'parsing') || Step.order(:id).first
    run = register_for_test_cleanup(
      Run.create!(project_id: project.id, step_id: step.id, status_id: 3, docker_build_id: build.id)
    )

    sign_in owner
    get run_path(run)
    assert_response :success
    assert_includes response.body, 'test/asap_run_panel:v8.8'
    assert_includes response.body, digest[0, 19]
  ensure
    # A destroyed run is archived in del_runs, which keeps a reference to the build: destroy the run here
    # and drop its archive row, or the build cannot be cleaned up after the test.
    run&.destroy
    DelRun.where(docker_build_id: build.id).delete_all if build
  end
end
