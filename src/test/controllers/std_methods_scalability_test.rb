# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'

# The public Method scalability page and the plot on a method's page (std_methods#scalability, #show).
class StdMethodsScalabilityTest < ActionDispatch::IntegrationTest
  def sample_data
    step = Step.new(id: 1, name: 'normalization', label: 'Normalization', rank: 1)
    methods = [StdMethod.new(id: 11, name: 'seurat_log', label: 'LogNormalize [Seurat]', step_id: 1),
               StdMethod.new(id: 12, name: 'never', label: 'Never run', step_id: 1)]
    runs = [5_000, 50_000, 500_000].map { |c| { 'id' => 'benchmark', 't' => c / 100.0, 'm' => c * 20.0, 'c' => 16, 'nber_cols' => c, 'nber_rows' => 30_000 } }
    model = RunResourcePrediction.fit(runs.map { |r| { nber_cols: r['nber_cols'], nber_rows: r['nber_rows'], y: r['t'] } })
    MethodScalability.assemble(version_id: 8, steps: [step], methods: methods, run_stats: { 11 => { 'runs' => runs } },
                               models: ->(_id, measure) { measure == 't' ? model : nil }, data_date: Time.zone.now)
  end

  test 'the scalability page is public and draws one panel per step' do
    MethodScalability.stub(:for_version, sample_data) do
      get scalability_std_methods_path
    end
    assert_response :success
    assert_includes response.body, 'Method scalability'
    assert_includes response.body, 'data-controller="method-scalability"'
    assert_includes response.body, 'data-method-scalability-target="panel"'
    assert_includes response.body, '<h2 class="px-1 text-base font-semibold text-gray-900">Normalization</h2>'
    assert_includes response.body, 'No run yet: Never run.'
    assert_includes response.body, 'From 100&#39;000 cells', "the app's thousands separator"
    assert_includes response.body, 'LogNormalize [Seurat]'
  end

  test 'the scalability page without data says so' do
    MethodScalability.stub(:for_version, nil) do
      get scalability_std_methods_path
    end
    assert_response :success
    assert_includes response.body, 'No measurements yet.'
  end

  test 'the index links to the scalability page; editing stays admin-only' do
    get std_methods_path
    assert_response :success
    assert_includes response.body, scalability_std_methods_path
    get new_std_method_path
    assert_redirected_to std_methods_path
  end

  test 'a method page shows its run time and memory plot' do
    hex = SecureRandom.hex(4)
    step = register_for_test_cleanup(Step.create!(name: "scal_show_#{hex}", label: 'Normalization', rank: 1))
    method = register_for_test_cleanup(StdMethod.create!(name: "scal_show_#{hex}", label: 'LogNormalize [Seurat]',
                                                         step_id: step.id, obsolete: false))
    data = sample_data
    one = data.except(:panels, :empty_steps).merge(panels: [data[:panels].first.merge(methods: [data[:panels].first[:methods].first])])
    MethodScalability.stub(:for_method, ->(m) { m.id == method.id ? one : nil }) do
      get std_method_path(method)
    end
    assert_response :success
    assert_includes response.body, 'Run time and memory by number of cells'
    assert_includes response.body, 'data-controller="method-scalability"'
    assert_includes response.body, 'data-measure="time"'
    assert_includes response.body, 'data-measure="ram"'
    assert_includes response.body, 'data-method-scalability-labels-value="false"'
  end
end
