# frozen_string_literal: true

require 'test_helper'
require 'ostruct'

# The visualization reads only the two plotted components of an embedding (h5py), instead of every component as JSON
# through ASAP.jar ExtractMetadata (345 MB and a 24 GB JVM for 50 components of 1 million cells).
class H5DataServiceEmbeddingCoordinatesTest < ActiveSupport::TestCase
  def with_exec(stdout:, success: true, stderr: '')
    original = H5DataService.method(:docker_exec_h5_python3!)
    calls = []
    H5DataService.define_singleton_method(:docker_exec_h5_python3!) do |*argv, stdin_data:, **_opts|
      calls << { argv: argv, script: stdin_data }
      [stdout, stderr, OpenStruct.new(success?: success)]
    end
    yield calls
  ensure
    H5DataService.define_singleton_method(:docker_exec_h5_python3!, original)
  end

  test 'returns [x, y] pairs of the two requested components and passes them to the script' do
    with_exec(stdout: { k: 50, x: [1.5, -2.25, nil], y: [0.0, 3.125, 4.0] }.to_json) do |calls|
      coords = H5DataService.get_embedding_coordinates('/p/output.loom', '/col_attrs/_harmony', dim_x: 7, dim_y: 3)
      assert_equal [[1.5, 0.0], [-2.25, 3.125], [nil, 4.0]], coords
      assert_equal ['/p/output.loom', '/col_attrs/_harmony', '7', '3'], calls.first[:argv]
      assert_includes calls.first[:script], 'node[:, idx] if cells_first'
    end
  end

  test 'raises ArgumentError for dims out of range' do
    with_exec(stdout: { error: 'dim_x/dim_y out of range for embedding with 2 dimensions (got dim_x=3, dim_y=1)' }.to_json) do
      assert_raises(ArgumentError) do
        H5DataService.get_embedding_coordinates('/p/output.loom', '/col_attrs/_umap', dim_x: 3, dim_y: 1)
      end
    end
  end

  test 'fallback uses ExtractMetadata when the h5py read fails, but not for invalid dims' do
    original = H5DataService.method(:get_metadata_vector)
    seen = nil
    H5DataService.define_singleton_method(:get_metadata_vector) do |file, path, dim_x: 1, dim_y: 2|
      seen = [file, path, dim_x, dim_y]
      [[9.0, 8.0]]
    end
    with_exec(stdout: '', success: false, stderr: 'boom') do
      coords = H5DataService.get_embedding_coordinates_with_fallback('/p/output.loom', '/col_attrs/_pca', dim_x: 2, dim_y: 1)
      assert_equal [[9.0, 8.0]], coords
      assert_equal ['/p/output.loom', '/col_attrs/_pca', 2, 1], seen
    end
    seen = nil
    with_exec(stdout: { error: 'dim_x/dim_y out of range for embedding with 2 dimensions (got dim_x=1, dim_y=1)' }.to_json) do
      assert_raises(ArgumentError) do
        H5DataService.get_embedding_coordinates_with_fallback('/p/output.loom', '/col_attrs/_umap', dim_x: 1, dim_y: 1)
      end
      assert_nil seen
    end
  ensure
    H5DataService.define_singleton_method(:get_metadata_vector, original)
  end
end
