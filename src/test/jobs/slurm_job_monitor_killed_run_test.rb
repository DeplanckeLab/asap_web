# frozen_string_literal: true

require 'test_helper'
require 'tmpdir'
require 'fileutils'

# Error message of a run whose SLURM job failed (SlurmJobMonitorJob#extract_error_message).
# - A container killed by the system (out of memory) printed nothing: the run ended with "Job exited with non-zero
#   status (see exec.err or exec.out for details)". It now gets the generic crash message, shared by every step.
# - A script that reported its error in output.json (asap_run's ErrorJSON contract, e.g. export_h5ad) ended with
#   "SLURM job finished with status: failed" (runs #838270-838272): the script's message is now used.
class SlurmJobMonitorKilledRunTest < ActiveSupport::TestCase
  setup do
    @tmp_root = Dir.mktmpdir('slurm-monitor-killed')
    @previous_user_data_dir = ENV['USER_DATA_DIR']
    ENV['USER_DATA_DIR'] = @tmp_root
  end

  teardown do
    destroy_registered_test_records!
    ENV['USER_DATA_DIR'] = @previous_user_data_dir
    FileUtils.rm_rf(@tmp_root) if @tmp_root.present?
  end

  test 'killed run: generic crash message, unless the script reported its own error' do
    step, run, output_dir = failed_run!
    File.write(output_dir + 'exec_run_details.log', "Command exited with non-zero status 137\nE=1:02.00,M=987654\n")
    File.write(output_dir + 'exec.err', "Warning message:\nsome R warning\n")

    job = SlurmJobMonitorJob.new
    assert_equal "The #{step.label} run was stopped by the system (exit status 137), most likely because it ran out of memory.",
                 job.send(:extract_error_message, run)

    File.write(output_dir + 'exec.out', { displayed_error: 'Too many cells for this method.' }.to_json)
    assert_equal 'Too many cells for this method.', job.send(:extract_error_message, run)
  end

  test "the script's error in this run's output.json is used; one left by an earlier run is not" do
    _step, run, output_dir = failed_run!
    File.write(output_dir + 'exec_run_details.log', "Command exited with non-zero status 1\nE=0:12.00,M=12345\n")
    output_json = output_dir + 'output.json'
    message = 'Loom to H5AD conversion failed: Unable to open object (component not found)'
    File.write(output_json, { displayed_error: message }.to_json)

    job = SlurmJobMonitorJob.new
    assert_equal message, job.send(:extract_error_message, run)

    stale = (run.submitted_at - 3600).to_time
    File.utime(stale, stale, output_json.to_s)
    assert_nil job.send(:extract_error_message, run), 'an output.json older than the run must not be reported'
  end

  private

  def failed_run!
    step = Step.where(multiple_runs: true).where.not(label: [nil, '']).first
    skip 'no step with multiple runs in the test database' unless step
    skip 'running status missing' unless Status.exists?(id: 2)

    user = register_for_test_cleanup(
      User.create!(email: "killed_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    project = create_test_project!(user_id: user.id)
    run = register_for_test_cleanup(
      Run.create!(project_id: project.id, step_id: step.id, status_id: 2, user_id: user.id,
                  submitted_at: Time.now - 60, attrs_json: '{}', command_json: '{}')
    )
    output_dir = Pathname.new(@tmp_root) + user.id.to_s + project.key + step.name + run.id.to_s
    FileUtils.mkdir_p(output_dir)
    [step, run, output_dir]
  end
end
