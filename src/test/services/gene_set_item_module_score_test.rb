# frozen_string_literal: true

require 'test_helper'

# The runner of gene-set scores records the pid of ASAP.jar on the request and reports ASAP.jar's own error message.
class GeneSetItemModuleScoreTest < ActiveSupport::TestCase
  def request_for_test(status: 'running')
    user = register_for_test_cleanup(
      User.create!(email: "msrun_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    project = create_test_project!(user_id: user.id, input_filename: 'input_file.loom')
    register_for_test_cleanup(
      ModuleScoreRequest.create!(
        request_id: SecureRandom.uuid, project_id: project.id, user_id: user.id, item_id: 'manual_local:abc',
        loom_file: 'parsing/output.loom', dataset: '/matrix', status: status
      )
    )
  end

  test 'returns the output of the command and clears the pid' do
    request = request_for_test
    stdout = GeneSetItemModuleScore.new(request).send(:run_tracked_command, ['sh', '-c', 'echo \'{"scores":[1.5]}\''])
    assert_equal "{\"scores\":[1.5]}\n", stdout
    assert_nil request.reload.pid
  end

  test 'raises with the displayed_error of a failed command' do
    request = request_for_test
    cmd = ['sh', '-c', 'echo \'{"displayed_error":"The dataset /row_attrs/_Sum is not a genes x cells matrix"}\'; exit 255']
    error = assert_raises(ArgumentError) { GeneSetItemModuleScore.new(request).send(:run_tracked_command, cmd) }
    assert_equal 'ModuleScore execution failed: The dataset /row_attrs/_Sum is not a genes x cells matrix', error.message
  end
end
