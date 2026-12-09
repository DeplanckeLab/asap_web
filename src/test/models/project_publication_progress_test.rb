# frozen_string_literal: true

require 'test_helper'

class ProjectPublicationProgressTest < ActiveSupport::TestCase
  include ActionCable::TestHelper

  setup do
    @user = register_for_test_cleanup(
      User.create!(email: "pubprog_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    @project = create_test_project!(user_id: @user.id, input_filename: 'input_file.loom', public: false)
    @stream = "project_#{@project.id}"
  end

  def last_publication_broadcast
    broadcasts(@stream).map { |raw| JSON.parse(raw) }.reverse.find { |msg| msg['publication'] }
  end

  test 'start_publishing sets the queued step and broadcasts it' do
    @project.start_publishing!

    progress = @project.reload.publication_progress
    assert_equal 'queued', progress['step']
    assert_equal 2.0, progress['progress']
    message = last_publication_broadcast
    assert_equal 'publication_progress', message['event']
    assert_equal 'queued', message.dig('publication', 'progress', 'step')
    assert_equal Project::PUBLICATION_STEPS.map { |s| s[:key] }, message.dig('publication', 'steps').map { |s| s['key'] }
  end

  test 'report_publication_progress persists and broadcasts while publishing' do
    @project.start_publishing!

    assert @project.report_publication_progress!(step: 'export', progress: 35, message: 'Exporting', current: 1, total: 2)

    progress = @project.reload.publication_progress
    assert_equal %w[export 35.0 Exporting 1 2], progress.values_at('step', 'progress', 'message', 'current', 'total').map(&:to_s)
    assert_equal 'export', last_publication_broadcast.dig('publication', 'progress', 'step')
  end

  test 'report_publication_progress is ignored once publication is cancelled' do
    @project.start_publishing!
    stale = Project.find(@project.id)
    @project.cancel_publishing!

    refute stale.report_publication_progress!(step: 'validation', progress: 80, message: 'Validating')
    assert_nil @project.reload.publication_progress
  end

  test 'abort clears progress and broadcasts the outcome' do
    @project.start_publishing!
    @project.abort_publishing!(reason: 'export failed')

    assert_nil @project.reload.publication_progress
    publication = last_publication_broadcast['publication']
    assert_equal 'aborted', publication['finished']
    assert_equal 'export failed', publication['error']
    assert_equal false, publication['being_published']
  end

  test 'finalize clears progress and broadcasts public' do
    @project.start_publishing!
    @project.finalize_publication!

    assert_nil @project.reload.publication_progress
    publication = last_publication_broadcast['publication']
    assert_equal 'public', publication['finished']
    assert_equal true, publication['public']
  end
end
