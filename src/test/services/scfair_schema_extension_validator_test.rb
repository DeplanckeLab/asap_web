# frozen_string_literal: true

require 'minitest/mock'
require_relative 'test_base_without_fixtures'
require_relative 'spatial_test_helpers'
require_relative 'perturb_test_helpers'
require 'tmpdir'

class ScfairSchemaExtensionValidatorTest < TestBaseWithoutFixtures
  include SpatialTestHelpers
  include PerturbTestHelpers

  def atac_check(result, field)
    result[:valid_checks].find { |entry| entry[:field] == field }
  end

  test 'multiome mixed with other assays fails the ATAC assay rule and still asks for the fragments file' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: { 'obs/assay_ontology_term_id' => ['EFO:0030059', 'EFO:0009899'] },
      format: 'h5ad'
    ).call

    assays = result[:errors].find { |entry| entry[:field] == 'extension.atac.assays' }
    assert_match(/mixes scATAC-seq and other assays/, assays[:message])
    assert_match(/EFO:0009899/, assays[:message])
    assert result[:warnings].any? { |entry| entry[:field] == 'extension.atac.fragments' }
    assert_equal 'failed', atac_check(result, 'extension.atac')[:status]
  end

  test 'scATAC-seq mixed with other assays fails the ATAC assay rule' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: { 'obs/assay_ontology_term_id' => ['EFO:0010891', 'EFO:0009899'] },
      format: 'h5ad'
    ).call

    assert_equal 'failed', atac_check(result, 'extension.atac.assays')[:status]
    # The only ATAC warning of a single-file check is the fragments file it cannot receive
    assert_equal ['extension.atac.fragments'], result[:warnings].map { |entry| entry[:field] }.grep(/\Aextension\.atac/)
  end

  test 'paired and unpaired scATAC-seq assays are not mixed' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: { 'obs/assay_ontology_term_id' => ['EFO:0030059', 'EFO:0010891'] },
      format: 'h5ad'
    ).call

    message = atac_check(result, 'extension.atac.assays')[:message]
    assert_match(/all paired assays or all unpaired assays/, message)
    assert_match(/paired: EFO:0030059; unpaired: EFO:0010891/, message)
  end

  test 'all paired or all unpaired scATAC-seq assays pass the assay rule' do
    paired = Scfair::SchemaExtensionValidator.new(
      field_values: { 'obs/assay_ontology_term_id' => ['EFO:0030059', 'EFO:0920135'] },
      format: 'h5ad'
    ).call
    unpaired = Scfair::SchemaExtensionValidator.new(
      field_values: { 'obs/assay_ontology_term_id' => ['EFO:0010891', 'EFO:0030007'] },
      format: 'h5ad'
    ).call

    assert_equal 'passed', atac_check(paired, 'extension.atac.assays')[:status]
    assert_match(/paired scATAC-seq/, atac_check(paired, 'extension.atac.assays')[:message])
    assert_equal 'passed', atac_check(unpaired, 'extension.atac.assays')[:status]
    assert_match(/unpaired scATAC-seq/, atac_check(unpaired, 'extension.atac.assays')[:message])
  end

  test 'sciATAC-seq EFO:0920119, outside scATAC-seq EFO:0010891 in EFO, brings the atac schema' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: { 'obs/assay_ontology_term_id' => ['EFO:0920119'] },
      format: 'h5ad'
    ).call

    assert_equal 'passed', atac_check(result, 'extension.atac.assays')[:status]
    assert_match(/unpaired scATAC-seq/, atac_check(result, 'extension.atac.assays')[:message])
    assert result[:warnings].any? { |entry| entry[:field] == 'extension.atac.fragments' }
    assert Scfair::SchemaExtensionValidator.atac_enabled?(field_values: { '/col_attrs/assay_ontology_term_id' => ['EFO:0920117'] })
  end

  test 'ATAC datasets require is_primary_data True for every observation' do
    run = lambda do |values|
      Scfair::SchemaExtensionValidator.new(
        field_values: { 'obs/assay_ontology_term_id' => ['EFO:0010891'], 'obs/is_primary_data' => values },
        format: 'h5ad'
      ).call
    end

    failed = run.call(%w[True False])
    assert_match(/MUST be all True/, failed[:errors].find { |e| e[:field] == 'extension.atac.is_primary_data' }[:message])
    assert_equal 'passed', atac_check(run.call(%w[True]), 'extension.atac.is_primary_data')[:status]
  end

  test 'a single-file check warns that the fragments file must be submitted with the dataset' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: { 'obs/assay_ontology_term_id' => ['EFO:0010891'] },
      format: 'h5ad'
    ).call

    warning = result[:warnings].find { |entry| entry[:field] == 'extension.atac.fragments' }
    assert_match(/Exactly one fragments file MUST be submitted/, warning[:message])
    assert_equal 'warning', atac_check(result, 'extension.atac.fragments')[:status]
    refute result[:errors].any? { |entry| entry[:field].start_with?('extension.atac') }
  end

  test 'project compliance fails when the project has no fragments file' do
    Dir.mktmpdir('scfair_atac_') do |dir|
      result = Scfair::SchemaExtensionValidator.new(
        field_values: { '/col_attrs/assay_ontology_term_id' => ['EFO:0010891'] },
        format: 'loom',
        project_compliance: true,
        fragment_assets_dir: dir
      ).call

      error = result[:errors].find { |entry| entry[:field] == 'extension.atac.fragments' }
      assert_match(/Exactly one fragments file MUST be submitted/, error[:message])
      assert_equal 'failed', atac_check(result, 'extension.atac.fragments')[:status]
    end
  end

  # The fragments file content checks run through Scfair::FragmentsFileValidator (stubbed runner and lookup here).
  FragmentsRunnerStub = Struct.new(:summary_hash, :calls) do
    def summary(fragments_path:, dataset_path:)
      calls << [fragments_path, dataset_path]
      summary_hash
    end
  end

  SequencesLookupStub = Struct.new(:list) do
    def genome_sequences_at_release(organism_term:, release:, assembly: nil)
      list
    end
  end

  def fragments_summary(chromosome: '1', missing_obs: 0)
    { 'bgzf' => { 'valid' => true, 'eof_marker' => true }, 'rows' => 10, 'issues' => {},
      'chromosomes' => [{ 'name' => chromosome, 'rows' => 10, 'max_end' => 5_000 }],
      'obs' => { 'source' => '/col_attrs/CellID', 'n_obs' => 3, 'missing_count' => missing_obs, 'missing_examples' => ['AAAC-1'] } }
  end

  def atac_project_validator(dir, runner, list: AsapData::EnsemblGenomeSequences::List.new(fasta: 'H.fa.gz', lengths: { '1' => 10_000 }))
    Scfair::SchemaExtensionValidator.new(
      field_values: { '/col_attrs/assay_ontology_term_id' => ['EFO:0010891'],
                      '/attrs/organism_ontology_term_id' => ['NCBITaxon:9606'], '/attrs/ensembl_release' => ['115'] },
      format: 'loom',
      project_compliance: true,
      fragment_assets_dir: dir,
      dataset_path: File.join(dir, 'output.loom'),
      lookup: SequencesLookupStub.new(list),
      fragments_runner: runner
    )
  end

  test 'project compliance passes with the fragments file and warns when its tabix index is missing' do
    Dir.mktmpdir('scfair_atac_') do |dir|
      File.write(File.join(dir, 'dna_accessibility.tsv.bgz'), 'x')
      runner = FragmentsRunnerStub.new(fragments_summary, [])
      run = -> { atac_project_validator(dir, runner).call }

      without_tbi = run.call
      assert_equal 'passed', atac_check(without_tbi, 'extension.atac.fragments')[:status]
      assert without_tbi[:warnings].any? { |entry| entry[:field] == 'extension.atac.tabix' }
      refute without_tbi[:errors].any? { |entry| entry[:field].start_with?('extension.atac') }

      File.write(File.join(dir, 'dna_accessibility.tsv.bgz.tbi'), 'x')
      with_tbi = run.call
      refute with_tbi[:warnings].any? { |entry| entry[:field].start_with?('extension.atac') }
      assert_equal 'passed', atac_check(with_tbi, 'extension.atac')[:status]
    end
  end

  test 'project compliance checks the fragments file content against the dataset' do
    Dir.mktmpdir('scfair_atac_') do |dir|
      File.write(File.join(dir, 'dna_accessibility.tsv.bgz'), 'x')
      File.write(File.join(dir, 'dna_accessibility.tsv.bgz.tbi'), 'x')
      calls = []

      ok = atac_project_validator(dir, FragmentsRunnerStub.new(fragments_summary, calls)).call
      assert_equal [[File.join(dir, 'dna_accessibility.tsv.bgz'), File.join(dir, 'output.loom')]], calls
      assert_equal %w[passed passed passed],
                   %w[format chromosomes barcodes].map { |c| atac_check(ok, "extension.atac.fragments.#{c}")[:status] }

      bad = atac_project_validator(dir, FragmentsRunnerStub.new(fragments_summary(chromosome: 'chr1', missing_obs: 1), [])).call
      assert_equal %w[extension.atac.fragments.barcodes extension.atac.fragments.chromosomes],
                   bad[:errors].map { |entry| entry[:field] }.sort
      assert_equal 'failed', atac_check(bad, 'extension.atac')[:status]

      unverified = atac_project_validator(dir, FragmentsRunnerStub.new(fragments_summary, []), list: nil).call
      assert_equal ['extension.atac.fragments.chromosomes'], unverified[:warnings].map { |entry| entry[:field] }
      assert_equal 'passed', atac_check(unverified, 'extension.atac')[:status]
    end
  end

  # A single-file check takes the fragments file as an optional input (fragments_path) and then runs the same
  # content checks as project validation; it takes no tabix index.
  def atac_file_check_validator(runner, fragments_path:, field_values: nil,
                                list: AsapData::EnsemblGenomeSequences::List.new(fasta: 'H.fa.gz', lengths: { '1' => 10_000 }))
    Scfair::SchemaExtensionValidator.new(
      field_values: field_values || { 'obs/assay_ontology_term_id' => ['EFO:0010891'],
                                      'uns/organism_ontology_term_id' => ['NCBITaxon:9606'], 'uns/ensembl_release' => ['115'] },
      format: 'h5ad',
      dataset_path: '/data/fus/7/input_file.h5ad',
      lookup: SequencesLookupStub.new(list),
      fragments_runner: runner,
      fragments_path: fragments_path
    )
  end

  test 'a file check given a fragments file checks it against the dataset as project validation does' do
    calls = []
    ok = atac_file_check_validator(FragmentsRunnerStub.new(fragments_summary, calls),
                                   fragments_path: '/data/fus/8/input_file.tsv.bgz').call

    assert_equal [['/data/fus/8/input_file.tsv.bgz', '/data/fus/7/input_file.h5ad']], calls
    assert_equal 'passed', atac_check(ok, 'extension.atac.fragments')[:status]
    assert_equal %w[passed passed passed],
                 %w[format chromosomes barcodes].map { |c| atac_check(ok, "extension.atac.fragments.#{c}")[:status] }
    assert_equal 'skipped', atac_check(ok, 'extension.atac.tabix')[:status]
    assert_empty ok[:warnings].map { |entry| entry[:field] }.grep(/\Aextension\.atac/)
    assert_equal 'passed', atac_check(ok, 'extension.atac')[:status]

    bad = atac_file_check_validator(FragmentsRunnerStub.new(fragments_summary(chromosome: 'chr1', missing_obs: 1), []),
                                    fragments_path: '/data/fus/8/input_file.tsv.bgz').call
    assert_equal %w[extension.atac.fragments.barcodes extension.atac.fragments.chromosomes],
                 bad[:errors].map { |entry| entry[:field] }.sort
    assert_equal 'failed', atac_check(bad, 'extension.atac')[:status]
  end

  test 'a file check without a fragments file keeps its warning and runs no fragments check' do
    calls = []
    result = atac_file_check_validator(FragmentsRunnerStub.new(fragments_summary, calls), fragments_path: nil).call

    assert_empty calls
    warning = result[:warnings].find { |entry| entry[:field] == 'extension.atac.fragments' }
    assert_match(/\AExactly one fragments file MUST be submitted with the dataset/, warning[:message])
    assert_equal 'warning', atac_check(result, 'extension.atac.fragments')[:status]
    assert_nil atac_check(result, 'extension.atac.fragments.format')
    assert_nil atac_check(result, 'extension.atac.tabix')
    refute result[:errors].any? { |entry| entry[:field].start_with?('extension.atac') }
  end

  test 'a fragments file given with a dataset outside the atac schema is not checked' do
    calls = []
    result = atac_file_check_validator(FragmentsRunnerStub.new(fragments_summary, calls),
                                       fragments_path: '/data/fus/8/input_file.tsv.bgz',
                                       field_values: { 'obs/assay_ontology_term_id' => ['EFO:0009899'] }).call

    assert_empty calls
    assert_equal 'skipped', atac_check(result, 'extension.atac')[:status]
    fragments = atac_check(result, 'extension.atac.fragments')
    assert_equal 'skipped', fragments[:status]
    assert_match(/not checked/, fragments[:message])
    refute result[:warnings].any? { |entry| entry[:field].start_with?('extension.atac') }
  end

  test 'project validation ignores a fragments_path and reads the project fragments file' do
    Dir.mktmpdir('scfair_atac_') do |dir|
      File.write(File.join(dir, 'dna_accessibility.tsv.bgz'), 'x')
      calls = []
      Scfair::SchemaExtensionValidator.new(
        field_values: { '/col_attrs/assay_ontology_term_id' => ['EFO:0010891'] },
        format: 'loom', project_compliance: true, fragment_assets_dir: dir,
        dataset_path: File.join(dir, 'output.loom'), lookup: SequencesLookupStub.new(nil),
        fragments_runner: FragmentsRunnerStub.new(fragments_summary, calls), fragments_path: '/elsewhere.tsv.bgz'
      ).call
      assert_equal [[File.join(dir, 'dna_accessibility.tsv.bgz'), File.join(dir, 'output.loom')]], calls
    end
  end

  test 'a multiome file check warns about the fragments file, and not about the absent analysis_pipeline' do
    field_values = {
      'obs/assay_ontology_term_id' => ['EFO:0030059']
    }

    result = Scfair::SchemaExtensionValidator.new(field_values: field_values, format: 'h5ad').call

    # A single-file check cannot receive the fragments file (a warning); an absent analysis_pipeline is
    # skipped (OPTIONAL), with no warning.
    assert result[:warnings].any? { |entry| entry[:field] == 'extension.atac.fragments' }
    refute result[:warnings].any? { |entry| entry[:field] == 'extension.analysis_json' }
    assert_equal 1, result[:valid_checks].count { |entry| entry[:status] == 'warning' }
  end

  def analysis_json_check(result)
    result[:valid_checks].find { |entry| entry[:field] == 'extension.analysis_json' }
  end

  # analysis_pipeline is OPTIONAL (schema.md): an absent key is skipped, never a warning.
  test 'skips analysis_json without a warning when analysis_pipeline is absent outside project compliance' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: { 'obs/assay_ontology_term_id' => ['EFO:0030059'] },
      format: 'h5ad'
    ).call

    refute result[:warnings].any? { |entry| entry[:field] == 'extension.analysis_json' }
    assert_equal 'skipped', analysis_json_check(result)[:status]
    assert_equal 'analysis_pipeline not present (optional)', analysis_json_check(result)[:message]
  end

  test 'skips analysis_json with the project message when analysis_pipeline is absent for loom project validation' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: { '/col_attrs/assay_ontology_term_id' => ['EFO:0030059'] },
      format: 'loom',
      project_compliance: true
    ).call

    refute result[:warnings].any? { |entry| entry[:field] == 'extension.analysis_json' }
    assert_equal 'skipped', analysis_json_check(result)[:status]
    assert_equal 'ASAP will save/update the performed analysis in /attrs/analysis_pipeline before project validation and at download time.',
                 analysis_json_check(result)[:message]
  end

  test 'skips analysis_json with the project message when analysis_pipeline is absent for h5ad project validation' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: { 'obs/assay_ontology_term_id' => ['EFO:0030059'] },
      format: 'h5ad',
      project_compliance: true
    ).call

    refute result[:warnings].any? { |entry| entry[:field] == 'extension.analysis_json' }
    assert_equal 'ASAP will save/update the performed analysis in uns/analysis_pipeline before project validation and at download time.',
                 analysis_json_check(result)[:message]
  end

  test 'validates a present analysis_pipeline against schema_analysis_json.md' do
    example = File.read(Rails.root.join('test/fixtures/files/scfair/analysis_pipeline_example.json'))
    ok = Scfair::SchemaExtensionValidator.new(field_values: { 'uns/analysis_pipeline' => [example] }, format: 'h5ad').call

    assert_equal 'passed', analysis_json_check(ok)[:status]
    refute ok[:errors].any? { |entry| entry[:field] == 'extension.analysis_json' }

    doc = JSON.parse(example)
    doc['steps'][0]['step_category'] = 'Mapping'
    bad = Scfair::SchemaExtensionValidator.new(
      field_values: { '/attrs/analysis_pipeline' => [JSON.generate(doc)] },
      format: 'loom'
    ).call

    assert_equal 'failed', analysis_json_check(bad)[:status]
    assert_includes bad[:errors], { field: 'extension.analysis_json', message: 'steps[0].step_category "Mapping" is not an allowed category (or "Other")' }

    not_object = Scfair::SchemaExtensionValidator.new(field_values: { 'uns/analysis_pipeline' => ['"a string"'] }, format: 'h5ad').call
    assert_includes not_object[:errors], { field: 'extension.analysis_json', message: 'analysis_pipeline MUST be a JSON object (found string)' }
  end

  test 'skips spatial extension when no spatial metadata or assay is present' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: { 'obs/assay_ontology_term_id' => ['EFO:0009899'] },
      format: 'h5ad'
    ).call

    spatial = result[:valid_checks].find { |entry| entry[:field] == 'extension.spatial' }
    assert_equal 'skipped', spatial[:status]
  end

  test 'requires spatial is_single for spatial assays' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: {
        'obs/assay_ontology_term_id' => ['EFO:0022857'],
        'uns/spatial/A1/images/hires' => ['__array__']
      },
      format: 'h5ad'
    ).call

    assert result[:errors].any? { |entry| entry[:field].start_with?('extension.spatial') }
    spatial = result[:valid_checks].find { |entry| entry[:field] == 'extension.spatial' }
    assert_equal 'failed', spatial[:status]
  end

  test 'requires visium obs fields only when spatial is_single is true' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: {
        'obs/assay_ontology_term_id' => ['EFO:0022857'],
        'uns/spatial/is_single' => ['true']
      },
      format: 'h5ad'
    ).call

    message = result[:errors].find { |entry| entry[:field] == 'extension.spatial.obs' }[:message]
    assert_includes message, 'obs/array_row'
    assert_includes message, 'obs/array_col'
    assert_includes message, 'obs/in_tissue'
  end

  test 'does not require visium obs fields when spatial is_single is false' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: {
        'obs/assay_ontology_term_id' => ['EFO:0022857'],
        'uns/spatial/is_single' => ['false']
      },
      format: 'h5ad'
    ).call

    spatial = result[:valid_checks].find { |entry| entry[:field] == 'extension.spatial' }
    assert_equal 'passed', spatial[:status]
  end

  test 'detects spatial extension from flattened loom metadata' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: visium_spatial_field_values(format: 'loom'),
      format: 'loom'
    ).call

    spatial = result[:valid_checks].find { |entry| entry[:field] == 'extension.spatial' }
    assert_equal 'passed', spatial[:status]
  end

  test 'passes a multi-library Xenium dataset written to the spatial schema' do
    fields = other_spatial_field_values(libraries: %w[lib1 lib2]).merge(
      'uns/spatial/lib1/segmentation/cell/segment_id' => ['__array__'],
      'metadata/obs/columns' => %w[assay_ontology_term_id spatial_library_id segment_id]
    )

    result = with_spatial_lineage { Scfair::SchemaExtensionValidator.new(field_values: fields, format: 'h5ad').call }

    assert_empty result[:errors].select { |entry| entry[:field].start_with?('extension.spatial') }
    spatial = result[:valid_checks].find { |entry| entry[:field] == 'extension.spatial' }
    assert_equal 'passed', spatial[:status]
  end

  test 'passes the segmentation "not verified" warning through' do
    fields = other_spatial_field_values.merge('uns/spatial/lib1/segmentation/cell/segment_id' => ['__array__'])

    result = with_spatial_lineage { Scfair::SchemaExtensionValidator.new(field_values: fields, format: 'h5ad').call }

    assert(result[:warnings].any? { |entry| entry[:field] == 'extension.spatial.segmentation' && entry[:message].start_with?('Not verified') })
  end

  test 'passes on spatial image size warnings' do
    fields = other_spatial_field_values(assay: 'EFO:0920058').merge(
      'uns/spatial/lib1/images/hires' => ['__array__'],
      'uns/spatial/lib1/images/hires#shape' => ['8000,8000,3'],
      'uns/spatial/lib1/images/hires#dtype' => ['uint8'],
      'uns/spatial/lib1/scalefactors/tissue_hires_scalef' => ['0.1']
    )

    result = with_spatial_lineage { Scfair::SchemaExtensionValidator.new(field_values: fields, format: 'h5ad').call }

    assert result[:warnings].any? { |entry| entry[:field] == 'extension.spatial.images.hires' }
    assert_equal 'passed', result[:valid_checks].find { |entry| entry[:field] == 'extension.spatial' }[:status]
  end

  test 'rejects spatial embedding and spatial obs columns on a non-spatial dataset' do
    fields = {
      'obs/assay_ontology_term_id' => ['EFO:0009899'],
      'obs/in_tissue' => ['1'],
      'obsm/spatial' => ['__array__'],
      'obsm/spatial#shape' => ['10,2']
    }

    result = with_spatial_lineage { Scfair::SchemaExtensionValidator.new(field_values: fields, format: 'h5ad').call }

    assert result[:errors].any? { |entry| entry[:field] == 'extension.spatial.obsm' }
    assert result[:errors].any? { |entry| entry[:field] == 'extension.spatial.obs' }
    assert_equal 'failed', result[:valid_checks].find { |entry| entry[:field] == 'extension.spatial' }[:status]
  end

  test 'skips perturb extension when no perturb metadata is present' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: { 'obs/assay_ontology_term_id' => ['EFO:0009899'] },
      format: 'h5ad'
    ).call

    perturb = result[:valid_checks].find { |entry| entry[:field] == 'extension.perturb' }
    assert_equal 'skipped', perturb[:status]
  end

  test 'accepts a perturbation dataset of any organism (no perturb-specific organism list)' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: perturb_field_values(format: 'h5ad', organism: 'NCBITaxon:7227'),
      format: 'h5ad'
    ).call

    assert_empty result[:errors]
    refute result[:valid_checks].any? { |entry| entry[:field] == 'extension.perturb.organism' }
    refute Scfair::Rules.perturb_extension_rules.key?(:allowed_organisms)
  end

  test 'passes valid perturb extension metadata' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: perturb_field_values(format: 'h5ad'),
      format: 'h5ad'
    ).call

    perturb = result[:valid_checks].find { |entry| entry[:field] == 'extension.perturb' }
    assert_equal 'passed', perturb[:status]
    assert result[:errors].empty?
  end

  test 'requires genetic_perturbation_strategy when genetic_perturbation_id is present' do
    fields = perturb_field_values(format: 'h5ad')
    fields.delete('obs/genetic_perturbation_strategy')

    result = Scfair::SchemaExtensionValidator.new(field_values: fields, format: 'h5ad').call

    assert result[:errors].any? { |entry| entry[:field] == 'extension.perturb.strategy' }
    perturb = result[:valid_checks].find { |entry| entry[:field] == 'extension.perturb' }
    assert_equal 'failed', perturb[:status]
  end

  test 'requires genetic_perturbation_id when uns genetic_perturbations is present' do
    fields = perturb_field_values(format: 'loom')
    fields.delete('/col_attrs/genetic_perturbation_id')
    fields.delete('/col_attrs/genetic_perturbation_strategy')

    result = Scfair::SchemaExtensionValidator.new(field_values: fields, format: 'loom').call

    assert result[:errors].any? { |entry| entry[:field] == 'extension.perturb.obs.id' }
  end

  test 'validates protospacer sequence length and alphabet' do
    fields = perturb_field_values(format: 'h5ad', protospacer: 'ACGT')

    result = Scfair::SchemaExtensionValidator.new(field_values: fields, format: 'h5ad').call

    assert result[:errors].any? { |entry| entry[:message].include?('protospacer_sequence') }
  end

  test 'rejects legacy target_genomic_regions key naming' do
    fields = perturb_field_values(format: 'h5ad')
    fields['uns/genetic_perturbations/guide_a/target_genomic_regions'] = ['1:100-200(+)']

    result = Scfair::SchemaExtensionValidator.new(field_values: fields, format: 'h5ad').call

    assert result[:errors].any? { |entry| entry[:message].include?('unexpected key target_genomic_regions') }
  end
end
