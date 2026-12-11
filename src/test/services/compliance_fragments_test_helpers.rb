# frozen_string_literal: true

require 'fileutils'
require 'tmpdir'

ENV['ASAP_RUN_CONTAINER'] ||= 'asap_run_test'

# Standalone-check fragments tests (ComplianceFragmentsInput). The test database may lack the
# compliance_file_check upload type (the tests that need it then skip): these tests create it inside a
# transaction rolled back in teardown, so no other test run ever sees it, and every row they write goes
# with it (no register_for_test_cleanup needed).
module ComplianceFragmentsTestHelpers
  def self.included(base)
    base.setup do
      @fragments_tx_connection = ActiveRecord::Base.connection
      @fragments_tx_connection.begin_transaction(joinable: false, _lazy: false)
      @upload_type_id = UploadType.id_for('compliance_file_check') ||
                        UploadType.create!(name: 'compliance_file_check').id
      @fragments_tmp_root = Dir.mktmpdir('compliance-fragments')
      @fragments_previous_env = ENV.to_h.slice('UPLOAD_DATA_DIR', 'USER_DATA_DIR')
      ENV['UPLOAD_DATA_DIR'] = File.join(@fragments_tmp_root, 'fus')
      ENV['USER_DATA_DIR'] = File.join(@fragments_tmp_root, 'users')
      FileUtils.mkdir_p(ENV['UPLOAD_DATA_DIR'])
    end

    base.teardown do
      @fragments_tx_connection&.rollback_transaction if @fragments_tx_connection&.transaction_open?
      %w[UPLOAD_DATA_DIR USER_DATA_DIR].each { |key| ENV[key] = @fragments_previous_env[key] }
      FileUtils.rm_rf(@fragments_tmp_root) if @fragments_tmp_root.present?
    end
  end

  # A validation result as ScfairComplianceService returns it.
  def fake_validation_result(valid: true)
    {
      valid: valid,
      format: 'h5ad',
      schema_id: 'scfair_7_1_0',
      validated_at: Time.current.iso8601,
      field_values: {},
      checks_catalog: [],
      errors: [],
      warnings: [],
      valid_checks: [{ field: 'extension.atac.fragments', status: 'passed', message: 'ok' }],
      summary: { errors_count: 0, warnings_count: 0, valid_checks_count: 1 }
    }
  end

  # ScfairComplianceService.new stand-in that records its keyword arguments.
  def recording_compliance_service(calls, result: fake_validation_result)
    lambda do |**kwargs|
      calls << kwargs
      service = Object.new
      service.define_singleton_method(:validate) { result }
      service
    end
  end

  def fragments_fu_for(task_id)
    ComplianceFragmentsInput.for_task(task_id)
  end
end
