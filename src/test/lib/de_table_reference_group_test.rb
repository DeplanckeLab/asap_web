# frozen_string_literal: true

require 'test_helper'

# A v8 DE run writes one contrast at /attrs/_de_<num>_<method>. Its reference group is the run's group_ref; the table
# used the first category of the group metadata, so every run showed "0".
class DeTableReferenceGroupTest < ActiveSupport::TestCase
  test 'the reference group of a v8 DE output is the run group_ref' do
    user = register_for_test_cleanup(
      User.create!(email: "de_ref_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    project = create_test_project!(user_id: user.id, public: false, version_id: Version.order(id: :desc).first&.id)
    step = Step.find_by(name: 'de') || Step.order(:id).first
    groups = register_for_test_cleanup(
      Annot.create!(project_id: project.id, user_id: user.id, filepath: 'parsing/output.loom',
                    name: '/col_attrs/clusters', dim: 1, nber_cols: 30, latest_version: true, version_nber: 1,
                    list_cat_json: { '0' => 10, '1' => 10, '2' => 10 }.to_json)
    )
    runs = %w[1 2].map do |ref|
      register_for_test_cleanup(
        Run.create!(project_id: project.id, step_id: step.id, status_id: 3,
                    attrs_json: { 'groups_id' => groups.id, 'group_ref' => ref, 'group_comp' => 'null' }.to_json)
      )
    end
    runs.each_with_index do |run, i|
      register_for_test_cleanup(
        Annot.create!(project_id: project.id, user_id: user.id, run_id: run.id, filepath: 'de/output.loom',
                      name: "/attrs/_de_#{i + 1}_wilcoxon", dim: 2, nber_rows: 100, nber_cols: 9,
                      latest_version: true, version_nber: 1)
      )
    end

    rows = Basic.de_table_rows_for_runs(runs)
    assert_equal %w[1 2], rows.map { |r| r[:reference_group] }
    assert_equal [0, 0], rows.map { |r| r[:contrast_index] }
  end
end
