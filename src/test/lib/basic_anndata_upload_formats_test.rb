# frozen_string_literal: true

require 'test_helper'

# .zarr.zip (AnnData-Zarr) and .h5mu (MuData) uploads are parsed by parse.v8.py with its H5AD code.
class BasicAnndataUploadFormatsTest < ActiveSupport::TestCase
  test 'v8 parse reads ZARR and H5MU from the preparsed path and normalises their --sel like H5AD' do
    %w[H5AD ZARR H5MU].each do |type|
      assert_includes Basic::ANNDATA_PARSE_FILE_TYPES, type
      assert_includes Basic::PARSE_V8_PREPARSED_PATH_FILE_TYPES, type
    end
    %w[H5_10x LOOM RAW_TEXT].each { |type| assert_includes Basic::PARSE_V8_PREPARSED_PATH_FILE_TYPES, type }
    %w[RDS MEX].each { |type| refute_includes Basic::PARSE_V8_PREPARSED_PATH_FILE_TYPES, type }
  end

  test 'an .h5mu archive member selection resolves to the /X group' do
    h_prep = { 'file_path' => '/x/multiome.h5mu', 'list_groups' => [{ 'group' => '/layers/counts' }, { 'group' => '/X' }] }
    assert_equal '/X', Basic.h5ad_v8_sel_path('dir/multiome.h5mu', h_prep)
    assert_equal '/X', Basic.h5ad_v8_sel_path('input_file.zarr.zip',
                                              { 'file_path' => '/fus/1/input_file.zarr.zip', 'list_groups' => [{ 'group' => '/X' }] })
  end

  test 'preparsing formats ZARR and H5MU are kept; an archive member .h5mu is H5MU' do
    assert_equal 'ZARR', Basic.effective_preparsing_file_type('detected_format' => 'ZARR', 'file_path' => '/a/input_file.zarr.zip')
    assert_equal 'H5MU', Basic.effective_preparsing_file_type('detected_format' => 'H5MU', 'file_path' => '/a/input_file.h5mu')
    assert_equal 'H5MU', Basic.effective_preparsing_file_type('detected_format' => 'ARCHIVE', 'file_path' => '/a/dir/x.h5mu')
  end
end
