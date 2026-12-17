# frozen_string_literal: true

require 'test_helper'
require 'tmpdir'

# ProjectImporter#choose_matrix_selection! on an H5AD with several matrices and no /raw/X (e.g. Broad SCP3342).
class ExternalCatalogMatrixChoiceImportTest < ActiveSupport::TestCase
  FakeFu = Struct.new(:id, :upload_dir)

  setup do
    @version = Version.activated.where('id > 3').order(id: :desc).first || Version.order(id: :desc).first
    skip 'No Version available for importer tests' unless @version
    skip 'No single-cell ProjectType' unless ProjectType.find_by(tag: 'sc') || ProjectType.find_by('name ILIKE ?', '%single%')
    skip 'No bulk ProjectType' unless ProjectType.find_by(tag: 'bulk') || ProjectType.find_by('name ILIKE ?', '%bulk%')

    @user = register_for_test_cleanup(
      User.create!(email: "mchoice_#{SecureRandom.hex(4)}@example.com", password: 'password1234')
    )
    @dir = Pathname.new(Dir.mktmpdir('matrix_choice'))
    File.write(
      @dir.join('output.json'),
      {
        'detected_format' => 'H5AD',
        'list_groups' => [
          { 'group' => '/X', 'nber_rows' => 30, 'nber_cols' => 40, 'is_count' => 0, 'dtype' => 'float32' },
          { 'group' => '/layers/raw_count_cellbender', 'nber_rows' => 31, 'nber_cols' => 40, 'is_count' => 1 },
          { 'group' => '/layers/raw_count_cellranger', 'nber_rows' => 32, 'nber_cols' => 40, 'is_count' => 1 }
        ]
      }.to_json
    )
    @fu = FakeFu.new(987_654, @dir)
  end

  teardown do
    FileUtils.rm_rf(@dir) if @dir
  end

  def importer(ask:)
    ExternalCatalog::ProjectImporter.new(
      user: @user,
      version: @version,
      skip_archive: true,
      skip_publish: true,
      ask_user_choice: ask
    )
  end

  test 'UI import pauses for the project form' do
    err = assert_raises(ExternalCatalog::ProjectImporter::NeedsUserChoice) do
      importer(ask: true).send(:choose_matrix_selection!, @fu, nil)
    end
    assert_equal :matrix, err.reason
    assert_equal @fu, err.fu
  end

  test 'UI import pauses for an archive or a file with several datasets' do
    File.write(
      @dir.join('output.json'),
      { 'detected_format' => 'ARCHIVE', 'list_groups' => [{ 'group' => 'a.h5ad' }, { 'group' => 'b.h5ad' }] }.to_json
    )
    err = assert_raises(ExternalCatalog::ProjectImporter::NeedsUserChoice) do
      importer(ask: true).send(:choose_matrix_selection!, @fu, nil)
    end
    assert_equal :archive, err.reason
    assert_raises(ExternalCatalog::ProjectImporter::Error) { importer(ask: false).send(:choose_matrix_selection!, @fu, nil) }

    File.write(
      @dir.join('output.json'),
      { 'detected_format' => 'RDS', 'list_groups' => [{ 'group' => 'RNA' }, { 'group' => 'ADT' }] }.to_json
    )
    err = assert_raises(ExternalCatalog::ProjectImporter::NeedsUserChoice) do
      importer(ask: true).send(:choose_matrix_selection!, @fu, nil)
    end
    assert_equal :dataset, err.reason
    assert_equal 'RNA', importer(ask: false).send(:choose_matrix_selection!, @fu, nil).first
  end

  # GEO RAW.tar with one MTX triplet per sample (e.g. GSE296540): preparsing lists the members, no group.
  test 'UI import pauses for an archive whose members are only listed' do
    members = %w[
      GSM1_Rep1_barcodes.tsv.gz GSM1_Rep1_features.tsv.gz GSM1_Rep1_matrix.mtx.gz
      GSM2_Rep2_barcodes.tsv.gz GSM2_Rep2_features.tsv.gz GSM2_Rep2_matrix.mtx.gz
    ]
    File.write(
      @dir.join('output.json'),
      { 'detected_format' => 'ARCHIVE', 'file_path' => 'input_file.tar', 'list_groups' => [],
        'list_files' => members }.to_json
    )
    err = assert_raises(ExternalCatalog::ProjectImporter::NeedsUserChoice) do
      importer(ask: true).send(:choose_matrix_selection!, @fu, nil)
    end
    assert_equal :archive, err.reason
    assert_equal @fu, err.fu
    assert_raises(ExternalCatalog::ProjectImporter::Error) { importer(ask: false).send(:choose_matrix_selection!, @fu, nil) }

    # A format without groups and without archive members still goes on (type only).
    File.write(@dir.join('output.json'), { 'detected_format' => 'MEX', 'list_groups' => [] }.to_json)
    assert_equal [nil, {}, 'MEX'], importer(ask: true).send(:choose_matrix_selection!, @fu, nil)
  end

  test 'batch import uses the recommended matrix and its dimensions' do
    sel, dims, file_type = importer(ask: false).send(:choose_matrix_selection!, @fu, nil)
    assert_equal '/layers/raw_count_cellbender', sel
    assert_equal({ nber_rows: 31, nber_cols: 40 }, dims)
    assert_equal 'H5AD', file_type
  end
end
