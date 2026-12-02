# frozen_string_literal: true

require 'test_helper'

# Error text of a failed R integration (integrate.rake). A process killed for lack of memory prints nothing: the run
# (e.g. 1,074,610 cells from two projects) only said "R integration failed".
class BasicIntegrationErrorMessageTest < ActiveSupport::TestCase
  test 'a killed R process (exit status 137) is reported as stopped, probably out of memory' do
    ['', "Warning message:\nsome warning\n"].each do |output|
      msg = Basic.integration_command_error_message(output, context: 'R integration', exit_status: 137)
      assert_match(/\AR integration was stopped by the system \(exit status 137\)/, msg)
      assert_match(/ran out of memory/, msg)
      assert_match(/Integrate fewer cells/, msg)
    end
  end

  test 'the message survives the user-facing rewrite' do
    msg = Basic.integration_command_error_message('', context: 'R integration', exit_status: 137)
    assert_equal msg, Basic.integration_user_error_message("[IntegrateRake] #{msg}")
  end

  test 'an R error or a displayed_error is still reported as before' do
    assert_equal 'object x not found',
                 Basic.integration_command_error_message("Error in f(): object x not found\n", exit_status: 1)
    assert_equal 'Too few cells',
                 Basic.integration_command_error_message('{"displayed_error":"Too few cells"}', exit_status: 137)
  end

  test 'an empty output gives the exit status when it is known' do
    assert_equal 'R integration failed (exit status 1) without any message',
                 Basic.integration_command_error_message('', context: 'R integration', exit_status: 1)
    assert_equal 'R integration failed', Basic.integration_command_error_message('', context: 'R integration')
  end
end
