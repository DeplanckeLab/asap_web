# frozen_string_literal: true

require 'test_helper'
require 'tmpdir'

# MuData writes .h5mu files with a 512-byte user block before the HDF5 signature.
class BasicHdf5FileTest < ActiveSupport::TestCase
  SIGNATURE = "\x89HDF\r\n\x1a\n".b

  test 'hdf5_file? finds the HDF5 signature after a MuData user block; hdf5_superblock_file? only at offset 0' do
    Dir.mktmpdir do |dir|
      h5mu = File.join(dir, 'multiome.h5mu')
      File.binwrite(h5mu, ("\0".b * 512) + SIGNATURE + ("\0".b * 64))
      h5ad = File.join(dir, 'plain.h5ad')
      File.binwrite(h5ad, SIGNATURE + ("\0".b * 64))
      text = File.join(dir, 'matrix.tsv')
      File.write(text, "gene\tc1\nA\t1\n" * 200)

      assert Basic.hdf5_file?(h5mu)
      refute Basic.hdf5_superblock_file?(h5mu)
      assert Basic.hdf5_file?(h5ad)
      assert Basic.hdf5_superblock_file?(h5ad)
      refute Basic.hdf5_file?(text)
      refute Basic.hdf5_file?(File.join(dir, 'missing.h5mu'))
    end
  end
end
