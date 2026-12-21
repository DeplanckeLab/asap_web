# frozen_string_literal: true

require 'test_helper'
require 'open3'

# Uses a real loom (written in the asap_run container) so the existence check runs for real.
class AnndataMappingPersistServiceTest < ActiveSupport::TestCase
  LOOM = 'gene_filtering/1/output.loom'

  setup do
    @user = register_for_test_cleanup(User.create!(email: "amps_#{SecureRandom.hex(4)}@example.com", password: 'password1234'))
    @project = create_test_project!(user_id: @user.id, input_filename: 'input_file.h5ad')
    @project_dir = Pathname.new(ENV.fetch('USER_DATA_DIR')) + @user.id.to_s + @project.key
    @loom_path = @project_dir + LOOM
    FileUtils.mkdir_p(@loom_path.dirname)
    write_loom!(@loom_path)
  end

  teardown do
    FileUtils.rm_rf(@project_dir) if @project_dir
  end

  test 'existing_h5_paths returns the paths present, datasets and groups, with or without slash' do
    found = H5DataService.existing_h5_paths(
      @loom_path.to_s,
      ['/matrix', 'layers/spliced', '/layers/rmcov_1_fastmnn', '/col_attrs/X_umap', '/attrs', '/nope']
    )
    assert_equal ['/matrix', 'layers/spliced', '/col_attrs/X_umap', '/attrs'], found
  end

  test 'existing_h5_paths raises when the check cannot run' do
    assert_raises(RuntimeError) do
      H5DataService.existing_h5_paths((@project_dir + 'missing.loom').to_s, ['/matrix'])
    end
  end

  # Basic.loom_gene_index / H5DataService.loom_gene_index: whether the export needs a gene choice.
  test 'loom_gene_index counts repeated Ensembl IDs and genes not found in Ensembl' do
    path = @project_dir + 'parsing/genes.loom'
    FileUtils.mkdir_p(path.dirname)
    script = <<~PYTHON
      import h5py, numpy as np, sys
      with h5py.File(sys.argv[1], 'w') as f:
          f['row_attrs/Accession'] = np.array([b'ENSG1', b'ENSG1', b'ENSG1', b'ENSG2', b'__unknown', b'__unknown', b' '])
    PYTHON
    _out, err, status = Open3.capture3('docker', 'exec', '-i', ENV.fetch('ASAP_RUN_CONTAINER'), 'python3', '-',
                                       path.to_s, stdin_data: script)
    raise err unless status.success?

    index = H5DataService.loom_gene_index(path.to_s)
    assert_equal({ 'n_genes' => 6, 'n_repeated_ids' => 1, 'n_repeated_rows' => 3, 'n_unknown' => 2 }, index)
    assert Scfair::GenePolicy.choice_needed?(index)
    # The test loom of setup has unique IDs.
    refute Scfair::GenePolicy.choice_needed?(H5DataService.loom_gene_index(@loom_path.to_s))
  end

  test 'mapping drops layers and obsm entries whose Annot rows have no data in the loom' do
    create_annots!
    result = AnndataMappingPersistService.call(project: @project, loom_filepath: LOOM)

    assert result[:ok]
    assert_equal ['/layers/rmcov_1_fastmnn', '/col_attrs/X_gone'], result[:dropped_paths]
    written = JSON.parse(H5DataService.read_global_attr_string(@loom_path.to_s, AnndataMappingBuilder::LOOM_ATTR_PATH))
    assert_equal({ 'spliced' => '/layers/spliced' }, written['layers'])
    assert_nil written['raw_x_path']
    assert_equal({ 'X_umap' => '/col_attrs/X_umap' }, written['obsm'])
    assert_equal '/matrix', written['x_path']

    refute AnndataMappingPersistService.needs_update?(project: @project, loom_filepath: LOOM),
           'the pruned mapping must read as up to date, not rewritten on every check'
  end

  test 'a failed existence check keeps the mapping as built' do
    create_annots!
    original = H5DataService.method(:existing_h5_paths)
    H5DataService.define_singleton_method(:existing_h5_paths) { |*_args| raise 'container down' }
    result = AnndataMappingPersistService.call(project: @project, loom_filepath: LOOM)
    assert_equal [], result[:dropped_paths]
    written = JSON.parse(H5DataService.read_global_attr_string(@loom_path.to_s, AnndataMappingBuilder::LOOM_ATTR_PATH))
    assert_equal '/layers/rmcov_1_fastmnn', written['layers']['rmcov_1_fastmnn']
  ensure
    H5DataService.define_singleton_method(:existing_h5_paths, original) if original
  end

  private

  def create_annots!
    num_matrix = DataClass.find_by!(name: 'num_matrix')
    embedding = DataClass.find_by(name: 'embedding')
    base = { project_id: @project.id, user_id: @user.id, filepath: LOOM, latest_version: true }
    register_for_test_cleanup(
      Annot.create!(base.merge(name: '/matrix', dim: 3, nber_rows: 4, nber_cols: 3, data_class_ids: num_matrix.id.to_s)),
      Annot.create!(base.merge(name: '/layers/spliced', dim: 3, nber_rows: 4, nber_cols: 3)),
      # Left behind by a failed run: no such layer in the file.
      Annot.create!(base.merge(name: '/layers/rmcov_1_fastmnn', dim: 3, nber_rows: 4, nber_cols: 3)),
      Annot.create!(base.merge(name: '/col_attrs/X_umap', dim: 1, nber_rows: 2, nber_cols: 3,
                               data_class_ids: embedding&.id.to_s)),
      Annot.create!(base.merge(name: '/col_attrs/X_gone', dim: 1, nber_rows: 2, nber_cols: 3,
                               data_class_ids: embedding&.id.to_s))
    )
  end

  def write_loom!(path)
    script = <<~PYTHON
      import h5py, numpy as np, sys
      with h5py.File(sys.argv[1], 'w') as f:
          f['matrix'] = np.ones((4, 3), dtype='float32')
          f['layers/spliced'] = np.ones((4, 3), dtype='float32')
          f['col_attrs/CellID'] = np.array([b'c1', b'c2', b'c3'])
          f['col_attrs/X_umap'] = np.zeros((2, 3), dtype='float32')
          f['row_attrs/Accession'] = np.array([b'g1', b'g2', b'g3', b'g4'])
          f.create_group('attrs')
    PYTHON
    _out, err, status = Open3.capture3(
      'docker', 'exec', '-i', ENV.fetch('ASAP_RUN_CONTAINER'), 'python3', '-', path.to_s, stdin_data: script
    )
    raise "could not write test loom: #{err}" unless status.success?
  end
end
