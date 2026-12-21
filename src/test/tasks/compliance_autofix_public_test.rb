# frozen_string_literal: true

require 'test_helper'
require 'rake'
require 'minitest/mock'

# compliance:autofix_public reads the H5AD validation ASAP makes of every finished export (SlurmJobMonitorJob queues
# ScfairH5adValidationJob) instead of validating the file a second time.
class ComplianceAutofixPublicTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?('compliance:autofix_public')
    @runner = AutofixPublicRun.new
    @runner.define_singleton_method(:sleep) { |_seconds| nil }
    @runner.define_singleton_method(:log) { |_msg| nil }
    @run = Struct.new(:id).new(42)
  end

  test 'the validation queued when the export finished is awaited, not run again' do
    results = [nil, nil, { 'valid' => true }]
    Basic.stub(:scfair_h5ad_validation, ->(_run) { results.shift }) do
      ScfairH5adValidationJob.stub(:perform_now, ->(*) { flunk 'must not validate the H5AD again' }) do
        assert_equal({ 'valid' => true }, @runner.send(:h5ad_validation, @run))
      end
    end
  end

  test 'the task validates the H5AD itself only when no validation came' do
    validated = []
    stored = nil
    Basic.stub(:scfair_h5ad_validation, ->(_run) { stored }) do
      ScfairH5adValidationJob.stub(:perform_now, ->(id) { validated << id; stored = { 'valid' => false } }) do
        travel_to(Time.current) do
          test_case = self
          @runner.define_singleton_method(:sleep) { |_seconds| test_case.travel(31.minutes) }
          assert_equal({ 'valid' => false }, @runner.send(:h5ad_validation, @run))
        end
      end
    end
    assert_equal [42], validated
  end
end
