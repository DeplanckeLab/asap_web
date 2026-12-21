# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'

# Every successful H5AD export (output.h5ad) of a project that went through compliance is validated against scFAIR
# (ScfairH5adValidationJob, enqueued by SlurmJobMonitorJob), not only the former *.scfair.h5ad export.
class H5adExportValidationTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @user = register_for_test_cleanup(User.create!(email: "h5val_#{SecureRandom.hex(4)}@example.com", password: 'password1234'))
    @project = create_test_project!(user_id: @user.id, input_filename: 'input_file.loom')
    @project_dir = Pathname.new(ENV.fetch('USER_DATA_DIR')).join(@user.id.to_s, @project.key)
    FileUtils.mkdir_p(@project_dir.join('parsing'))
    @step = Step.find_by(name: 'export_h5ad') || Step.order(:id).first
  end

  teardown do
    FileUtils.rm_rf(@project_dir) if @project_dir
  end

  def export_run(output_name)
    register_for_test_cleanup(
      Run.create!(project_id: @project.id, step_id: @step.id, status_id: 3, user_id: @user.id, command_json: '{}',
                  attrs_json: { 'input_loom' => 'parsing/output.loom',
                                'output_h5ad_abs' => @project_dir.join('parsing', output_name).to_s }.to_json)
    )
  end

  test 'the job validates output.h5ad of a plain export and writes the result next to the run' do
    File.write(@project_dir.join('parsing/output.h5ad'), 'h5ad')
    run = export_run('output.h5ad')
    out_dir = @project_dir.join('export_h5ad', run.id.to_s)
    FileUtils.mkdir_p(out_dir)
    validated = []
    result = Struct.new(:errors, :warnings) { def valid? = errors.empty? }.new([], [])

    Basic.stub(:run_output_dir, out_dir) do
      CompliancePipeline.stub(:validate_project_h5ad, ->(path, *_args, **_kw) { validated << path; result }) do
        ScfairH5adValidationJob.perform_now(run.id)
      end
    end

    assert_equal [@project_dir.join('parsing/output.h5ad').to_s], validated
    payload = JSON.parse(File.read(out_dir.join(Basic::SCFAIR_H5AD_VALIDATION_FILENAME)))
    assert payload['valid']
    assert_equal 'parsing/output.h5ad', payload['h5ad']
  end

  test 'the job ignores a run of the former scFAIR export, which wrote another file' do
    File.write(@project_dir.join('parsing/output.h5ad'), 'h5ad')
    run = export_run('output.scfair.h5ad')
    CompliancePipeline.stub(:validate_project_h5ad, ->(*) { flunk 'must not validate' }) do
      ScfairH5adValidationJob.perform_now(run.id)
    end
  end

  test 'the monitor queues the validation only for a project that went through compliance' do
    export_step = Step.find_by(name: 'export_h5ad')
    skip 'no export_h5ad step' unless export_step
    @step = export_step
    run = export_run('output.h5ad')
    monitor = SlurmJobMonitorJob.new

    @project.define_singleton_method(:compliance_validation_run?) { false }
    assert_no_enqueued_jobs(only: ScfairH5adValidationJob) { monitor.send(:maybe_validate_scfair_h5ad!, run, @project) }
    @project.define_singleton_method(:compliance_validation_run?) { true }
    assert_enqueued_with(job: ScfairH5adValidationJob, args: [run.id]) do
      monitor.send(:maybe_validate_scfair_h5ad!, run, @project)
    end
  end
end
