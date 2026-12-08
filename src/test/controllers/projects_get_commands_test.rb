# frozen_string_literal: true

require 'test_helper'

# GET /projects/:key/get_commands: the project's runs as a shell script to reproduce the analysis.
class ProjectsGetCommandsTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @owner = register_for_test_cleanup(
      User.create!(email: "getcmd_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    @version = Version.activated.where('id > 3').order(id: :desc).first || Version.order(id: :desc).first
    @std_method = StdMethod.joins(:step).where(steps: { version_id: @version&.id }).where.not(steps: { name: 'parsing' })
                           .order(:id).first
    @step = @std_method&.step
    skip 'no version with a non-parsing step method in the test database' unless @version && @step

    @project = create_test_project!(user_id: @owner.id, version_id: @version.id)
    @project_dir = Pathname.new(ENV.fetch('USER_DATA_DIR')).join(@owner.id.to_s, @project.key).to_s
  end

  def add_run!(opts)
    command = {
      'docker_call' => 'docker run --rm fabdavid/asap_run:v8 -c',
      'program' => 'python -u step.v8.py',
      'args' => [],
      'opts' => opts
    }
    register_for_test_cleanup(
      Run.create!(
        project_id: @project.id, step_id: @step.id, std_method_id: @std_method.id, status_id: 3,
        command_json: command.to_json
      )
    )
  end

  test 'options pointing into the project directory are exported with $PROJECT_DIR' do
    add_run!([{ 'opt' => '-loom', 'value' => "#{@project_dir}/parsing/output.loom" }])

    sign_in @owner
    get get_commands_project_path(@project.key)

    assert_response :success
    assert_includes response.body, '-loom $PROJECT_DIR/parsing/output.loom'
    assert_not_includes response.body, @project_dir
  end

  test 'a value with an apostrophe is exported as one quoted argument' do
    add_run!([{ 'opt' => '-group', 'value' => "alpha'/beta' Kenyon cell" }])

    sign_in @owner
    get get_commands_project_path(@project.key)

    assert_response :success
    # Encoded for the shell layers of the exported `docker run ... "..."` line (see safe_cmdline_param_test).
    assert_includes response.body, "-group #{Basic.send(:safe_cmdline_param, "alpha'/beta' Kenyon cell")}"
    assert_includes response.body, %q(-group \"alpha'\\\\''/beta'\\\\'' Kenyon cell\")
  end

  test 'a run whose recorded command cannot be exported is left out, not the whole export' do
    add_run!([{ 'opt' => '-name', 'value' => "two\nlines" }])
    add_run!([{ 'opt' => '-loom', 'value' => "#{@project_dir}/parsing/output.loom" }])

    sign_in @owner
    get get_commands_project_path(@project.key)

    assert_response :success
    assert_includes response.body, '## Command not exported: one of its parameters contains characters not allowed'
    assert_not_includes response.body, 'two'
    assert_includes response.body, '-loom $PROJECT_DIR/parsing/output.loom'
  end
end
