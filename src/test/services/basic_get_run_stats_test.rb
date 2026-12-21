# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'

# Training data of the prediction models (Basic.get_run_stats), read with pluck since it also runs nightly.
class BasicGetRunStatsTest < ActiveSupport::TestCase
  test 'successful runs and deleted runs with sizes, in s, KB and cores; others left out' do
    hex = SecureRandom.hex(4)
    image = register_for_test_cleanup(DockerImage.create!(name: "test/asap_run_rs_#{hex}", tag: 'v8',
                                                          full_name: "test/asap_run_rs_#{hex}:v8"))
    version = register_for_test_cleanup(Version.create!(description: "run stats test #{hex}", activated: false))
    step = register_for_test_cleanup(Step.create!(name: "rs_step_#{hex}", label: 'RS', rank: 1, docker_image_id: image.id))
    method = register_for_test_cleanup(StdMethod.create!(name: "rs_method_#{hex}", label: 'RS', step_id: step.id,
                                                         docker_image_id: image.id, obj_attrs_json: '{}'))
    project = create_test_project!(version_id: version.id, public: false)
    run = lambda do |status, duration, ram, cores, params|
      Run.create!(project_id: project.id, step_id: step.id, std_method_id: method.id, status_id: status,
                  process_duration: duration, max_ram: ram, nber_cores: cores, pred_params_json: params.to_json)
    end
    ok = run.call(3, 120.5, 2048.0, 4, { 'nber_cols' => '5000', 'nber_rows' => 20_000, 'preview_max_cells' => 10 })
    failed = run.call(4, 30.0, 10.0, 1, { 'nber_cols' => 10, 'nber_rows' => 10 })
    zero = run.call(3, 0, 10.0, 1, { 'nber_cols' => 10, 'nber_rows' => 10 })
    no_size = run.call(3, 15.0, 10.0, 1, {})
    deleted = DelRun.create!(project_id: project.id, std_method_id: method.id, status_id: 3, process_duration: 60.0,
                             max_ram: nil, nber_cores: nil, pred_params_json: { 'nber_cols' => 100, 'nber_rows' => 50 }.to_json)

    list = Basic.stub(:get_asap_docker, image) { Basic.get_run_stats(version) }
    assert_equal 1, list.size
    entry = list.first
    assert_equal method.id, entry[:std_method_id]
    runs = entry[:runs].sort_by { |r| r[:t] }
    assert_equal [
      { :id => deleted.id, :t => 60.0, :m => nil, :c => 1, 'nber_cols' => 100, 'nber_rows' => 50 },
      { :id => ok.id, :t => 120.5, :m => 2_097_152, :c => 4, 'nber_cols' => 5000, 'nber_rows' => 20_000, 'preview_max_cells' => 10 }
    ], runs
  ensure
    Run.where(id: [ok, failed, zero, no_size].compact.map(&:id)).delete_all
    DelRun.where(id: deleted.id).delete_all if deleted
  end
end
