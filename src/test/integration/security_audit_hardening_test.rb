# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'
require 'tmpdir'

# Regression tests for the 2026-12 security audit: project key from the request, get_file
# authorization, project file path parameters, contact form limits and the CSP header.
class SecurityAuditHardeningTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @owner = register_for_test_cleanup(
      User.create!(email: "audit_owner_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    @viewer = register_for_test_cleanup(
      User.create!(email: "audit_viewer_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    @project = create_test_project!(user_id: @owner.id, public: false)
  end

  teardown do
    HomeController.contact_rate_limit_store = nil
    destroy_registered_test_records!
  end

  # --- project key ---

  test 'project keys must be plain lowercase letters and digits' do
    %w[../../../../etc a/b ABC key.with.dots].each do |key|
      project = Project.new(name: 'x', key: key)
      project.valid?
      assert project.errors[:key].any?, "#{key} should be refused"
    end
  end

  def key_for_new_project_as(user, requested_key)
    controller = ProjectsController.new
    controller.request = ActionDispatch::TestRequest.create
    controller.define_singleton_method(:current_user) { user }
    controller.send(:key_for_new_project, requested_key)
  end

  test 'a signed-in user cannot choose the key of a new project' do
    assert_nil key_for_new_project_as(@owner, '../../../../etc')
    assert_nil key_for_new_project_as(@owner, 'chosenkey1'), 'a free key from the request must not be used'
    assert_nil key_for_new_project_as(@viewer, @project.key), "another user's project key must not be reused"
    assert_equal @project.key, key_for_new_project_as(@owner, @project.key), 'the owner may recreate their project'
  end

  test 'update cannot change a project key' do
    sign_in @owner
    original = @project.key
    patch project_path(@project.key), params: { project: { key: 'otherkey12', name: @project.name } }
    assert_equal original, @project.reload.key
  end

  # --- get_file authorization ---

  test 'a view-only share cannot download raw files' do
    register_for_test_cleanup(Share.create!(project_id: @project.id, user_id: @viewer.id, view_perm: true, export_perm: false))
    sign_in @viewer
    get get_file_project_path(@project.key), params: { step: 'parsing', filename: 'output.loom' }
    assert_response :forbidden
  end

  test 'a share with export rights passes the authorization check' do
    register_for_test_cleanup(Share.create!(project_id: @project.id, user_id: @viewer.id, view_perm: true, export_perm: true))
    sign_in @viewer
    get get_file_project_path(@project.key), params: { step: 'parsing', filename: 'output.loom' }
    refute_equal 403, response.status
  end

  test 'non-readers get nothing, even the JSON and trajectory exceptions' do
    sign_in @viewer
    get get_file_project_path(@project.key), params: { step: 'parsing', filename: 'output.json' }
    refute_includes [200], response.status
    refute_match(/\A\s*[\[{]/, response.body.to_s)
  end

  test 'run logs are always served as plain text' do
    Dir.mktmpdir('audit-logs') do |root|
      previous = ENV['USER_DATA_DIR']
      ENV['USER_DATA_DIR'] = root
      log_dir = File.join(root, 'users', @owner.id.to_s, @project.key, 'parsing')
      FileUtils.mkdir_p(log_dir)
      File.write(File.join(log_dir, 'exec.out'), '<script>alert(1)</script>')
      sign_in @owner
      get get_file_project_path(@project.key),
          params: { step: 'parsing', filename: 'exec.out', content_type: 'text/html', display: '1' }
      assert_response :success
      assert_match %r{\Atext/plain}, response.media_type.to_s
    ensure
      ENV['USER_DATA_DIR'] = previous
    end
  end

  test 'data classes can only be changed by admins' do
    data_class = register_for_test_cleanup(DataClass.create!(name: "audit_dc_#{SecureRandom.hex(3)}"))
    delete data_class_path(data_class)
    assert DataClass.exists?(data_class.id), 'anonymous delete must not work'
    patch data_class_path(data_class), params: { data_class: { name: 'renamed' } }
    assert_not_equal 'renamed', data_class.reload.name
    sign_in @viewer
    delete data_class_path(data_class)
    assert DataClass.exists?(data_class.id), 'a non-admin user must not delete'
    get data_classes_path
    assert_response :success
  end

  test 'creation_status needs read access to the project' do
    sign_in @viewer
    get creation_status_project_path(@project.id), headers: { 'HTTP_ACCEPT' => 'application/json' }
    assert_response :forbidden
    refute_includes response.body, @project.key
  end

  test 'ORCID association needs the OAuth state of this session' do
    sign_in @owner
    get associate_orcid_path, params: { code: 'attacker-code' }
    assert_redirected_to edit_user_registration_path
    assert_match(/did not start from this session/, flash[:alert])

    get associate_orcid_path, params: { code: 'attacker-code', state: 'forged' }
    assert_match(/did not start from this session/, flash[:alert])
    assert_nil @owner.reload.orcid_user_id
  end

  test 'queue_position only queries the SLURM job recorded on a run of this project' do
    other_project = create_test_project!(user_id: @viewer.id, public: false)
    other_run = register_for_test_cleanup(Run.create!(project_id: other_project.id, step_id: Step.first.id, status_id: 1, slurm_job_id: '555'))
    queried = []
    fake = Object.new
    fake.define_singleton_method(:get_job_status) { |id, *_| queried << id; :pending }
    fake.define_singleton_method(:show_slurm_queue_line?) { |*_| false }
    sign_in @owner
    SlurmService.stub(:new, ->(**_) { fake }) do
      get queue_position_project_path(@project.key), params: { slurm_job_id: '1; touch /tmp/pwned' }, headers: { 'HTTP_ACCEPT' => 'application/json' }
      get queue_position_project_path(@project.key), params: { slurm_job_id: '555' }, headers: { 'HTTP_ACCEPT' => 'application/json' }
      get queue_position_project_path(@project.key), params: { run_id: other_run.id, slurm_job_id: '555' }, headers: { 'HTTP_ACCEPT' => 'application/json' }
      assert_response :not_found
    end
    assert_empty queried, 'no job outside this project may be queried'

    own_run = register_for_test_cleanup(Run.create!(project_id: @project.id, step_id: Step.first.id, status_id: 1, slurm_job_id: '777'))
    SlurmService.stub(:new, ->(**_) { fake }) do
      get queue_position_project_path(@project.key), params: { run_id: own_run.id, slurm_job_id: '1; id' }, headers: { 'HTTP_ACCEPT' => 'application/json' }
    end
    assert_response :success
    assert_equal [777], queried, "the run's own job id is used, not the requested one"
  end

  test 'creating needs read access to the project' do
    sign_in @viewer
    get creating_project_path(@project.id)
    assert_response :forbidden
    refute_includes response.body, @project.key
  end

  test 'the runs scaffold pages are admin only' do
    get runs_path
    assert_redirected_to unauthorized_path
    sign_in @viewer
    get runs_path
    assert_redirected_to unauthorized_path
  end

  test 'get_annot_info only accepts annotations of the requested project' do
    sc_type = ProjectType.find_by(id: 1)
    skip 'single-cell project type (id 1) missing in the test database' unless sc_type
    own_project = create_test_project!(user_id: @owner.id, public: false, project_type_id: sc_type.id)
    other_project = create_test_project!(user_id: @viewer.id, public: false, project_type_id: sc_type.id)
    own_annot = register_for_test_cleanup(Annot.create!(project_id: own_project.id, name: '/col_attrs/mine', filepath: 'parsing/output.loom', dim: 1))
    other_annot = register_for_test_cleanup(Annot.create!(project_id: other_project.id, name: '/col_attrs/secret', filepath: 'parsing/output.loom', dim: 1))
    sign_in @owner

    get get_annot_info_project_path(own_project.key), params: { annot_id: own_annot.id, cat_idx: 0 },
                                                      headers: { 'HTTP_ACCEPT' => 'application/json' }
    assert_response :success, 'an annotation of the project itself works'
    assert_equal own_annot.id, JSON.parse(response.body)['annot_id']

    get get_annot_info_project_path(own_project.key), params: { annot_id: other_annot.id, cat_idx: 0 },
                                                      headers: { 'HTTP_ACCEPT' => 'application/json' }
    assert_response :not_found
    assert_nil AnnotationStatus.find_by(annot_id: other_annot.id), "no status may be written for another project's annotation"
  end

  test 'password reset answers the same whether or not the account exists' do
    post user_password_path, params: { user: { email: @owner.email } }
    known = [response.status, flash[:notice]]
    post user_password_path, params: { user: { email: "nobody_#{SecureRandom.hex(4)}@example.com" } }
    assert_equal known, [response.status, flash[:notice]]
    assert_match(/If your email address exists/, flash[:notice].to_s)
  end

  # --- project file path parameters ---

  test 'file path parameters must stay inside the project' do
    sign_in @owner
    ['/etc/passwd', '../../other/parsing/output.loom', 'parsing/../../x.loom', "parsing\\output.loom"].each do |bad|
      get spatial_data_project_path(@project.key), params: { metadata_id: 1, loom_file: bad }, headers: { 'HTTP_ACCEPT' => 'application/json' }
      assert_response :bad_request, bad
    end
  end

  test 'relative file path parameters are accepted' do
    assert ProjectsController.safe_project_relative_path?('parsing/output.loom')
    assert ProjectsController.safe_project_relative_path?('cell_filtering/80169/output.loom')
    refute ProjectsController.safe_project_relative_path?('/data/asap2/users/1/abc/parsing/output.loom')
    refute ProjectsController.safe_project_relative_path?('~/x.loom')
  end

  # --- contact form ---

  test 'contact form refuses too many attachments' do
    files = Array.new(HomeController::CONTACT_MAX_ATTACHMENTS + 1) do |i|
      path = Rails.root.join('tmp', "audit_contact_#{SecureRandom.hex(3)}_#{i}.txt")
      File.write(path, 'x')
      Rack::Test::UploadedFile.new(path.to_s, 'text/plain')
    end
    post contact_submit_home_index_path, params: { subject: 'Hi', body: 'Hello', email: 'guest@example.com', attachments: files }
    assert_response :unprocessable_entity
  ensure
    Dir.glob(Rails.root.join('tmp', 'audit_contact_*.txt')).each { |f| File.delete(f) }
  end

  test 'contact form is rate limited per client' do
    HomeController.contact_rate_limit_store = ActiveSupport::Cache::MemoryStore.new
    ContactMailer.stub(:contact_email, ->(**_kw) { Struct.new(:deliver_now).new(true) }) do
      Integer(ENV.fetch('CONTACT_FORM_LIMIT', '5')).times do
        post contact_submit_home_index_path, params: { subject: 'Hi', body: 'Hello', email: 'guest@example.com' },
                                             headers: { 'HTTP_X_REAL_IP' => '198.51.100.77' }
        assert_response :redirect
      end
      post contact_submit_home_index_path, params: { subject: 'Hi', body: 'Hello', email: 'guest@example.com' },
                                           headers: { 'HTTP_X_REAL_IP' => '198.51.100.77' }
      assert_response :too_many_requests
    end
  end

  # --- Content Security Policy ---

  test 'pages send the enforced CSP directives' do
    get root_path
    csp = response.headers['Content-Security-Policy'].to_s
    assert_includes csp, "object-src 'none'"
    assert_includes csp, "base-uri 'self'"
    assert_includes csp, "frame-ancestors 'self'"
  end
end
