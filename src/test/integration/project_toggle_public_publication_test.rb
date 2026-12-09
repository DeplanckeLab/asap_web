# frozen_string_literal: true

require 'test_helper'

class ProjectTogglePublicPublicationTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include ActiveJob::TestHelper

  setup do
    @user = register_for_test_cleanup(
      User.create!(email: "togpub_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    @project = create_test_project!(user_id: @user.id, input_filename: 'input_file.loom', public: false)
    sign_in @user
  end

  test 'toggle_public start enqueues preparation and does not set public immediately' do
    original = Project.instance_method(:can_be_public?)
    Project.define_method(:can_be_public?) { [true, nil] }
    begin
      assert_enqueued_with(job: StartProjectPublicationJob, args: [@project.id, @user.id]) do
        post toggle_public_project_path(@project),
             params: { public: true },
             as: :json
      end
    ensure
      Project.define_method(:can_be_public?, original)
    end

    assert_response :success
    body = JSON.parse(response.body)
    assert body['success']
    assert body['being_published']
    refute body['public']

    @project.reload
    refute @project.public?
    assert @project.publishing?
  end

  test 'toggle_public cancel clears being_published' do
    @project.start_publishing!

    post toggle_public_project_path(@project),
         params: { public: false },
         as: :json

    assert_response :success
    body = JSON.parse(response.body)
    assert body['success']
    refute body['being_published']
    refute body['public']

    @project.reload
    refute @project.publishing?
    refute @project.public?
  end

  test 'publication_status returns the publication progress to the owner' do
    @project.start_publishing!
    @project.report_publication_progress!(step: 'validation', progress: 70, message: 'Validating')

    get publication_status_project_path(@project), as: :json

    assert_response :success
    body = JSON.parse(response.body)
    assert body['being_published']
    assert_equal 'validation', body.dig('progress', 'step')
    assert_equal Project::PUBLICATION_STEPS.size, body['steps'].size
  end

  test 'publication_status is forbidden to other users' do
    other = register_for_test_cleanup(
      User.create!(email: "togpub_other_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    sign_out @user
    sign_in other

    get publication_status_project_path(@project), as: :json

    assert_response :forbidden
  end
end
