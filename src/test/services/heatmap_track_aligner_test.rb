# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'

# H5DataService reads this at load time; the test stubs every loom read.
ENV['ASAP_RUN_CONTAINER'] ||= 'asap_run_test'

# Gene annotation tracks of a heatmap are aligned on the _StableID of each plotted row. Aligning on the label sent
# every R copy (Gene "Flg" on rows Flg, Flg.1, Flg.2) to the first loom row with that Gene.
class HeatmapTrackAlignerTest < ActiveSupport::TestCase
  LOOM_GENES = %w[Abc Flg Flg Flg Other].freeze
  LOOM_STABLE_IDS = [10, 11, 12, 13, 15].freeze
  TRACK = [0.5, 1.0, 2.0, 3.0, 4.0].freeze

  def vectors(path)
    { '/row_attrs/Gene' => LOOM_GENES, '/row_attrs/_StableID' => LOOM_STABLE_IDS }.fetch(path)
  end

  def row_values(meta)
    H5DataService.stub(:get_metadata_vector, ->(_loom, path, **_opts) { vectors(path) }) do
      HeatmapTrackAligner.row_values(meta, TRACK, 'unused.loom')
    end
  end

  test 'rows are aligned on row_stable_ids' do
    meta = { 'row_labels' => %w[Flg.2 Flg Flg.1 Other], 'row_stable_ids' => [13, 11, '12', 15.0] }
    assert_equal [3.0, 1.0, 2.0, 4.0], row_values(meta)
  end

  test 'a stable id missing from the loom gives no value' do
    meta = { 'row_labels' => %w[Flg Gone], 'row_stable_ids' => [11, 99] }
    assert_equal [1.0, nil], row_values(meta)
  end

  test 'runs without row_stable_ids keep the label lookup' do
    meta = { 'row_labels' => %w[Flg Other] }
    assert_equal [1.0, 4.0], row_values(meta)
  end
end
