# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'

# SLURM and slurmdb commands run without a shell, with ids validated first.
class SlurmShellSafetyTest < ActiveSupport::TestCase
  Status = Struct.new(:ok, :exitstatus) do
    def success? = ok
  end

  test 'job ids must be numeric (optionally an array task)' do
    assert SlurmService.valid_job_id?('12345')
    assert SlurmService.valid_job_id?('12345_7')
    ['12345; touch /tmp/x', '$(id)', '`id`', '1 2', '', nil, '-1'].each do |bad|
      refute SlurmService.valid_job_id?(bad), bad.inspect
    end
  end

  test 'get_job_status refuses malformed ids without running anything' do
    calls = []
    Open3.stub(:capture2e, ->(*args) { calls << args; ['', Status.new(true, 0)] }) do
      assert_equal :invalid_job, SlurmService.new(logger: Rails.logger).get_job_status('1; touch /tmp/pwned')
    end
    assert_empty calls
  end

  test 'get_job_status passes the id as a single argument to squeue' do
    calls = []
    Open3.stub(:capture2e, ->(*args) { calls << args; ["RUNNING\n", Status.new(true, 0)] }) do
      SlurmService.new(logger: Rails.logger).get_job_status('4242')
    end
    assert_equal %w[squeue -j 4242 -h -o %T], calls.first
  end

  test 'slurmdb queries carry no password and pass SQL as one argument' do
    calls = []
    Open3.stub(:capture3, ->(*args) { calls << args; ["0\n", '', Status.new(true, 0)] }) do
      SlurmAccountService.stub(:slurmdb_container, 'asap2_test-slurmdb-1') do
        refute SlurmAccountService.account_exists?(77)
      end
    end
    args = calls.first
    assert_equal %w[docker exec asap2_test-slurmdb-1 sh -c], args.first(5)
    refute args.any? { |a| a.include?('-pslurm') || a.match?(/-p\S/) }, 'no password on the command line'
    assert_equal "SELECT COUNT(*) FROM acct_table WHERE name='user_77' AND deleted=0;", args.last
  end

  test 'slurm account names require integer user ids' do
    assert_equal 'user_12', SlurmAccountService.account_name_for(12)
    assert_raises(ArgumentError) { SlurmAccountService.account_name_for("1'; DROP TABLE acct_table; --") }
  end
end
