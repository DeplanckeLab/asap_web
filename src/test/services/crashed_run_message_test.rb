# frozen_string_literal: true

require 'test_helper'
require 'tmpdir'

# Generic message for a run whose container crashed without reporting an error itself (same for every step).
class CrashedRunMessageTest < ActiveSupport::TestCase
  test 'killed (137) says out of memory, another status says it stopped without an error, 0 and nil give nothing' do
    assert_equal 'The HVG run was stopped by the system (exit status 137), most likely because it ran out of memory.',
                 CrashedRunMessage.for(137, what: 'The HVG run')
    assert_equal 'Parsing stopped with exit status 2 without reporting an error.', CrashedRunMessage.for(2, what: 'Parsing')
    assert_nil CrashedRunMessage.for(0)
    assert_nil CrashedRunMessage.for(nil)
    assert CrashedRunMessage.killed?(137)
    assert CrashedRunMessage.killed?('137')
    refute CrashedRunMessage.killed?(1)
  end

  test 'reads the exit status GNU time wrote in exec_run_details.log' do
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'exec_run_details.log')
      File.write(path, "Command exited with non-zero status 137\nE=0:41.20,M=98765432,x=137\n")
      assert_equal 137, CrashedRunMessage.exit_status_from_run_details(path)

      File.write(path, "Command terminated by signal 9\nE=0:41.20,M=98765432\n")
      assert_equal 137, CrashedRunMessage.exit_status_from_run_details(path)

      File.write(path, "E=0:41.20,M=12345\n")
      assert_nil CrashedRunMessage.exit_status_from_run_details(path)
    end
    assert_nil CrashedRunMessage.exit_status_from_run_details('/nonexistent/exec_run_details.log')
    assert_nil CrashedRunMessage.exit_status_from_run_details(nil)
  end

  test 'SLURM OUT_OF_MEMORY is a failed job, no longer an unknown status' do
    service = SlurmService.new(logger: Rails.logger)
    assert_equal :failed, service.send(:normalize_status, 'OUT_OF_MEMORY')
    assert_equal :failed, service.send(:normalize_status, 'OOM')
    assert_equal :failed, service.send(:normalize_status, 'FAILED')
  end
end
