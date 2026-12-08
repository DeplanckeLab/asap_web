# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'

# Guest sandbox keys must never match data a guest would then own (project, uploads).
class ProjectKeyGenerationTest < ActiveSupport::TestCase
  teardown { destroy_registered_test_records! }

  test 'random keys keep the project key format' do
    keys = Array.new(200) { Project.random_key }
    assert keys.all? { |k| k.match?(/\A[0-9a-z]{6}\z/) }
    assert_operator keys.uniq.size, :>, 190
  end

  test 'sandbox keys skip keys used by a project or a guest upload' do
    project = create_test_project!(sandbox: true, user_id: nil)
    upload_key = "up#{SecureRandom.hex(2)}"
    register_for_test_cleanup(
      Fu.create!(name: 'x.h5ad', upload_file_name: 'input_file.h5ad', upload_file_size: 0,
                 status: 'uploaded', project_key: upload_key)
    )
    fresh = "fr#{SecureRandom.hex(2)}"
    candidates = [project.key, upload_key, fresh]

    Project.stub(:random_key, -> { candidates.shift }) do
      assert_equal fresh, Project.generate_unique_sandbox_key
    end
  end

  test 'project keys skip keys already used by a project' do
    project = create_test_project!
    fresh = "fr#{SecureRandom.hex(2)}"
    candidates = [project.key, fresh]
    Project.stub(:random_key, -> { candidates.shift }) do
      assert_equal fresh, Project.generate_unique_key
    end
  end
end
