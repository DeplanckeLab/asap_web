# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'

# The DE text tables were built on the first visit of the DE tab (counts stayed on "Refreshing" for 25 s or more):
# a job now builds them when the DE run finishes.
class DeOutputTxtBuildJobTest < ActiveSupport::TestCase
  setup do
    @user = register_for_test_cleanup(
      User.create!(email: "de_txt_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    @project = create_test_project!(user_id: @user.id, public: false, version_id: Version.order(id: :desc).first&.id)
    @step = Step.find_by(name: 'de') || Step.order(:id).first
  end

  def de_run(status_id)
    register_for_test_cleanup(Run.create!(project_id: @project.id, step_id: @step.id, status_id: status_id))
  end

  test 'builds the tables of a finished DE run' do
    run = de_run(3)
    annot = register_for_test_cleanup(
      Annot.create!(project_id: @project.id, user_id: @user.id, run_id: run.id, filepath: 'de/output.loom',
                    name: '/attrs/_de_1_wilcoxon', dim: 2, nber_rows: 10, nber_cols: 9, latest_version: true,
                    version_nber: 1)
    )
    calls = []
    DeOutputTxtBuilder.stub(:build!, ->(project, annots, de_runs:) { calls << [project.id, annots.map(&:id), de_runs.map(&:id)] }) do
      DeOutputTxtBuildJob.perform_now(@project.id, run.id)
    end
    assert_equal [[@project.id, [annot.id], [run.id]]], calls
  end

  test 'does nothing for a failed run or a run of another project' do
    failed = de_run(4)
    other = create_test_project!(user_id: @user.id, public: false, version_id: @project.version_id)
    calls = []
    DeOutputTxtBuilder.stub(:build!, ->(*_args, **_kw) { calls << 1 }) do
      DeOutputTxtBuildJob.perform_now(@project.id, failed.id)
      DeOutputTxtBuildJob.perform_now(other.id, de_run(3).id)
    end
    assert_empty calls
  end
end
