# frozen_string_literal: true

require 'test_helper'
require 'tmpdir'
require 'minitest/mock'

# .zarr.zip and .h5mu uploads: project input name, and preparsing with a release before 8 (Java preparsing cannot read
# them).
class AnndataUploadFormatsPreparsingTest < ActiveSupport::TestCase
  test 'the project input keeps the .zarr.zip extension' do
    assert_equal ['input_file.zarr.zip', 'zarr.zip'],
                 ProjectInputFinalizerService.canonical_input_filename_parts('input_file.zarr.zip')
    assert_equal ['input_file.h5mu', 'h5mu'], ProjectInputFinalizerService.canonical_input_filename_parts('input_file.h5mu')
    assert_equal ['input_file.zip', 'zip'], ProjectInputFinalizerService.canonical_input_filename_parts('input_file.zip')
    assert_equal ['input_file.tar.gz', 'tar.gz'], ProjectInputFinalizerService.canonical_input_filename_parts('input_file.tar.gz')
  end

  test 'a release before 8 gets a message for .zarr.zip and .h5mu, and nothing for other formats' do
    fu = Fu.new(upload_file_name: 'input_file.zarr.zip')
    legacy = FuPreparsingService.new(fu, { version_id: 7 })
    message = legacy.send(:legacy_unsupported_upload_error, '/fus/1/input_file.zarr.zip')
    assert_equal 'ASAP reads AnnData-Zarr stores (.zarr.zip) from release 8. Select release 8 or a later one, or upload ' \
                 'an .h5ad file.', message
    assert_includes legacy.send(:legacy_unsupported_upload_error, '/fus/1/INPUT_FILE.H5MU'), 'MuData files (.h5mu)'
    assert_nil legacy.send(:legacy_unsupported_upload_error, '/fus/1/input_file.h5ad')
    assert_nil legacy.send(:legacy_unsupported_upload_error, '/fus/1/input_file.zip')
    assert_nil FuPreparsingService.new(fu, { version_id: 8 }).send(:legacy_unsupported_upload_error, '/fus/1/input_file.zarr.zip')
  end

  test 'preparsing with a release before 8 writes the message as displayed_error without running Java' do
    Dir.mktmpdir do |dir|
      upload_dir = Pathname.new(dir)
      File.binwrite(upload_dir + 'input_file.h5mu', 'x' * 16)
      File.write(upload_dir + 'output.err', 'stale stderr of an earlier run')
      fu = Fu.new(upload_file_name: 'input_file.h5mu', upload_file_size: 16, content_sha256: 'a' * 64)
      service = FuPreparsingService.new(fu, { version_id: 7 })
      service.instance_variable_set(:@upload_dir, upload_dir)

      fu.stub(:complete?, true) do
        service.stub(:run_preparsing, ->(*) { flunk 'preparsing must not run' }) do
          InputFileSha256.stub(:public_project_warning, nil) do
            result = service.call
            assert_includes result[:summary][:displayed_error], 'MuData files (.h5mu) from release 8'
            assert_equal 0, result[:summary][:dataset_count]
            assert_equal [result[:summary][:displayed_error]], result[:warnings]
          end
        end
      end
      refute (upload_dir + 'output.err').exist?
    end
  end
end
