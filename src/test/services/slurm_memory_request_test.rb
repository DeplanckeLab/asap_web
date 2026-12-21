# frozen_string_literal: true

require 'test_helper'

# SLURM --mem from the predicted RAM: 1.5x the prediction, at least 1 GB more, capped at the largest node.
class SlurmMemoryRequestTest < ActiveSupport::TestCase
  test 'large predictions get 1.5x' do
    assert_equal 15_360, SlurmService.memory_request_mb(10 * 1024 * 1024) # 10 GB predicted -> 15 GB
  end

  test 'small predictions get at least 1 GB more' do
    assert_equal 1_124, SlurmService.memory_request_mb(100 * 1024) # 100 MB predicted -> 1,124 MB
    assert_equal 3_072, SlurmService.memory_request_mb(2 * 1024 * 1024) # 2 GB: 1.5x = 3 GB = +1 GB
  end

  test 'capped at the largest node' do
    assert_equal 120_000, SlurmService.memory_request_mb(100 * 1024 * 1024, max_node_mb: 120_000)
    assert_equal 15_360, SlurmService.memory_request_mb(10 * 1024 * 1024, max_node_mb: 120_000)
    assert_equal 15_360, SlurmService.memory_request_mb(10 * 1024 * 1024, max_node_mb: 0), 'unknown node size: no cap'
  end

  test 'no prediction, no --mem' do
    [nil, 0, -5, ''].each { |kb| assert_nil SlurmService.memory_request_mb(kb), kb.inspect }
  end
end
