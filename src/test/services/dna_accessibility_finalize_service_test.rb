# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

class DnaAccessibilityFinalizeServiceTest < TestBaseWithoutFixtures
  setup do
    @parsing_dir = Pathname.new(Dir.mktmpdir('dna_accessibility'))
  end

  teardown do
    FileUtils.rm_rf(@parsing_dir) if @parsing_dir && @parsing_dir.exist?
  end

  test 'download_assets lists tabix and index relative to parsing' do
    assets = DnaAccessibilityFinalizeService.download_assets(@parsing_dir)
    by_type = assets.index_by { |asset| asset[:upload_type_name] }

    tabix = by_type.fetch('dna_accessibility')
    assert_equal 'parsing/dna_accessibility.tsv.bgz', tabix[:rel_path]
    assert_equal 'DNA accessibility (tabix)', tabix[:label]
    refute tabix[:present]
    assert_equal 0, tabix[:size]

    index = by_type.fetch('dna_accessibility_tbi')
    assert_equal 'parsing/dna_accessibility.tsv.bgz.tbi', index[:rel_path]
    assert_equal 'DNA accessibility index', index[:label]
    refute index[:present]
    assert_equal 0, index[:size]
  end

  test 'download_assets reports present files and sizes' do
    fragments = @parsing_dir.join('dna_accessibility.tsv.bgz')
    tbi = @parsing_dir.join('dna_accessibility.tsv.bgz.tbi')
    File.write(fragments, 'fragments')
    File.write(tbi, 'index')

    assets = DnaAccessibilityFinalizeService.download_assets(@parsing_dir)
    by_type = assets.index_by { |asset| asset[:upload_type_name] }

    assert by_type.fetch('dna_accessibility')[:present]
    assert_equal File.size(fragments), by_type.fetch('dna_accessibility')[:size]
    assert by_type.fetch('dna_accessibility_tbi')[:present]
    assert_equal File.size(tbi), by_type.fetch('dna_accessibility_tbi')[:size]
    assert DnaAccessibilityFinalizeService.assets_present?(@parsing_dir)
  end

  test 'assets_present is false when only one asset exists' do
    File.write(@parsing_dir.join('dna_accessibility.tsv.bgz'), 'fragments')

    refute DnaAccessibilityFinalizeService.assets_present?(@parsing_dir)
  end

  # --------------------------------------------------- .tsv.gz names (Cell Ranger's atac_fragments.tsv.gz and .tbi)

  test 'extension_for reads the double extensions of the fragments file and its index' do
    {
      'atac_fragments.tsv.bgz' => '.tsv.bgz',
      'atac_fragments.tsv.gz' => '.tsv.gz',
      'ATAC_FRAGMENTS.TSV.GZ' => '.tsv.gz',
      'atac_fragments.tsv.bgz.tbi' => '.tsv.bgz.tbi',
      'atac_fragments.tsv.gz.tbi' => '.tsv.gz.tbi',
      'atac_fragments.gz' => '.gz',
      'atac_fragments.tbi' => '.tbi'
    }.each do |name, extension|
      assert_equal extension, DnaAccessibilityFinalizeService.extension_for(name), name
    end
  end

  test 'fragments may be named .tsv.bgz or .tsv.gz, and their index .tsv.bgz.tbi or .tsv.gz.tbi' do
    {
      'dna_accessibility' => %w[atac_fragments.tsv.bgz atac_fragments.tsv.gz],
      'dna_accessibility_tbi' => %w[atac_fragments.tsv.bgz.tbi atac_fragments.tsv.gz.tbi]
    }.each do |upload_type_name, names|
      names.each do |name|
        DnaAccessibilityFinalizeService.validate_filename!(name, upload_type_name: upload_type_name)
      rescue DnaAccessibilityFinalizeService::Error => e
        flunk "#{name} refused: #{e.message}"
      end
    end
    assert_equal %w[.tsv.bgz .tsv.gz], DnaAccessibilityFinalizeService.allowed_extensions_for('dna_accessibility')
  end

  test 'other names are still refused, with a message naming both extensions' do
    {
      'dna_accessibility' => %w[atac_fragments.tsv atac_fragments.gz atac_fragments.bgz atac_fragments.tsv.gz.tbi],
      'dna_accessibility_tbi' => %w[atac_fragments.tbi atac_fragments.gz.tbi atac_fragments.tsv.gz]
    }.each do |upload_type_name, names|
      names.each do |name|
        error = assert_raises(DnaAccessibilityFinalizeService::Error, name) do
          DnaAccessibilityFinalizeService.validate_filename!(name, upload_type_name: upload_type_name)
        end
        expected = upload_type_name == 'dna_accessibility' ? /\.tsv\.bgz or \.tsv\.gz file/ : /\.tsv\.bgz\.tbi or \.tsv\.gz\.tbi file/
        assert_match expected, error.message
      end
    end
  end

  # Fu and project stand-ins: the service reads file_path, name and upload_file_name, and calls update!.
  StagedFu = Struct.new(:file_path, :name, :upload_file_name, :updates) do
    def update!(attrs)
      updates << attrs
    end
  end
  StubProject = Struct.new(:id, :key, :data_dir)

  test 'a .tsv.gz fragments file and its .tsv.gz.tbi index are stored under the project asset names' do
    project = StubProject.new(42, 'dnagz1', @parsing_dir.join('project'))
    {
      'dna_accessibility' => ['atac_fragments.tsv.gz', 'input_file.tsv.gz', 'dna_accessibility.tsv.bgz'],
      'dna_accessibility_tbi' => ['atac_fragments.tsv.gz.tbi', 'input_file.tsv.gz.tbi', 'dna_accessibility.tsv.bgz.tbi']
    }.each do |upload_type_name, (name, staged_name, stored_name)|
      source = @parsing_dir.join(staged_name)
      File.binwrite(source, "#{upload_type_name}-bytes")
      fu = StagedFu.new(source, name, staged_name, [])

      result = DnaAccessibilityFinalizeService.new(fu: fu, project: project, upload_type_name: upload_type_name).call

      assert_equal stored_name, result[:filename]
      assert_equal "#{upload_type_name}-bytes", File.binread(project.data_dir.join('parsing', stored_name))
      assert_equal 'completed', fu.updates.last[:status]
    end
    assert DnaAccessibilityFinalizeService.assets_present?(project.data_dir.join('parsing'))
  end
end
