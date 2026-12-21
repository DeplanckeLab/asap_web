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

  test 'selection: validated projects by default, the others with INCLUDE_UNVALIDATED, by version, skipping recent validations' do
    old_v, new_v = Version.where('id > ?', Project::LEGACY_ASAP_OLD_MAX_VERSION_ID).order(:id).limit(2).pluck(:id)
    skip 'Two versions after the legacy ones are needed' unless new_v
    user = register_for_test_cleanup(User.create!(email: "autofix_sel_#{SecureRandom.hex(4)}@example.com",
                                                  password: 'password1234'))
    make = lambda do |version_id, validated_at|
      project = create_test_project!(user_id: user.id, key: "af#{SecureRandom.hex(3)}", public: true,
                                     version_id: version_id)
      if validated_at
        ComplianceValidation.create!(project_id: project.id, passed: false, errors_count: 1, warnings_count: 0,
                                     valid_checks_count: 0, validated_at: validated_at)
      end
      project.key
    end
    never = make.call(old_v, nil)
    old_validated = make.call(new_v, 3.days.ago)
    today = make.call(new_v, 1.hour.ago)
    mine = [never, old_validated, today]
    pick = lambda do |env|
      keys = env.keys
      saved = keys.to_h { |k| [k, ENV[k]] }
      env.each { |k, v| ENV[k] = v }
      AutofixPublicRun.new.selected_projects.map(&:key) & mine
    ensure
      saved.each { |k, v| ENV[k] = v }
    end

    assert_equal [old_validated, today], pick.call({})
    assert_equal mine, pick.call('INCLUDE_UNVALIDATED' => '1')
    assert_equal [never], pick.call('INCLUDE_UNVALIDATED' => '1', 'VERSIONS' => old_v.to_s)
    assert_equal [never, old_validated],
                 pick.call('INCLUDE_UNVALIDATED' => '1', 'SKIP_VALIDATED_SINCE' => 1.day.ago.iso8601)
    assert_equal [old_validated], pick.call('VERSIONS' => new_v.to_s, 'SKIP_VALIDATED_SINCE' => 1.day.ago.iso8601)
  end
end
