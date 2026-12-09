# frozen_string_literal: true

require 'test_helper'

class StartProjectPublicationJobTest < ActiveSupport::TestCase
  def with_replaced_singleton(mod, method_name, impl)
    original = mod.method(method_name)
    mod.define_singleton_method(method_name, &impl)
    yield
  ensure
    mod.define_singleton_method(method_name, original)
  end

  setup do
    @user = register_for_test_cleanup(
      User.create!(email: "startpub_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    @project = create_test_project!(user_id: @user.id, input_filename: 'input_file.loom', public: false)
  end

  test 'perform no-ops when project is not being_published' do
    called = false
    with_replaced_singleton(ProjectPublicationService, :prepare!, ->(*, **) { called = true }) do
      StartProjectPublicationJob.perform_now(@project.id, @user.id)
    end

    refute called
  end

  test 'perform prepares publication with the requesting user' do
    @project.start_publishing!
    calls = []
    with_replaced_singleton(ProjectPublicationService, :prepare!, lambda { |proj, user_id:, **|
      calls << [proj.id, user_id]
      { status: 'waiting' }
    }) do
      StartProjectPublicationJob.perform_now(@project.id, @user.id)
    end

    assert_equal [[@project.id, @user.id]], calls
  end

  test 'perform aborts publication when preparation raises' do
    @project.start_publishing!
    with_replaced_singleton(ProjectPublicationService, :prepare!, ->(*, **) { raise 'disk full' }) do
      StartProjectPublicationJob.perform_now(@project.id, @user.id)
    end

    @project.reload
    refute @project.publishing?
    assert_match(/Publication failed: disk full/, @project.publication_error)
  end
end
