# frozen_string_literal: true

require 'test_helper'

# Error text of a failed R integration (integrate.rake). A process killed for lack of memory prints nothing: the run
# (e.g. 1,074,610 cells from two projects) only said "R integration failed". The crash message is the generic one
# shared by every run; advice for integration comes from integration.v8.R's own displayed_error.
class BasicIntegrationErrorMessageTest < ActiveSupport::TestCase
  test 'a killed R process (exit status 137) gets the generic crash message, with no step advice' do
    ['', "Warning message:\nsome warning\n"].each do |output|
      msg = Basic.integration_command_error_message(output, context: 'R integration', exit_status: 137)
      assert_equal 'R integration was stopped by the system (exit status 137), most likely because it ran out of memory.', msg
    end
  end

  test 'the message survives the user-facing rewrite' do
    msg = Basic.integration_command_error_message('', context: 'R integration', exit_status: 137)
    assert_equal msg, Basic.integration_user_error_message("[IntegrateRake] #{msg}")
  end

  test "the script's own error (displayed_error) or an R error is reported as before" do
    assert_equal 'object x not found',
                 Basic.integration_command_error_message("Error in f(): object x not found\n", exit_status: 1)
    too_big = 'The selected projects hold more than 2,147,483,647 non-zero values: integrate fewer cells.'
    assert_equal too_big,
                 Basic.integration_command_error_message({ displayed_error: too_big }.to_json, exit_status: 1)
  end

  test 'an empty output gives the exit status when it is known' do
    assert_equal 'R integration stopped with exit status 1 without reporting an error.',
                 Basic.integration_command_error_message('', context: 'R integration', exit_status: 1)
    assert_equal 'R integration failed', Basic.integration_command_error_message('', context: 'R integration')
  end
end
