# frozen_string_literal: true

require_relative 'test_base_without_fixtures'
require_relative 'perturb_test_helpers'

class ScfairPerturbExtensionValidatorTest < TestBaseWithoutFixtures
  include PerturbTestHelpers

  UNS = 'uns/genetic_perturbations'

  def validate(field_values)
    Scfair::PerturbExtensionValidator.new(field_values: field_values, format: 'h5ad').call
  end

  def messages(result, field)
    result[:errors].select { |entry| entry[:field] == field }.map { |entry| entry[:message] }
  end

  def with_entry(field_values, id, role:)
    field_values.merge(
      "#{UNS}/#{id}/role" => [role],
      "#{UNS}/#{id}/protospacer_sequence" => ['ACGTACGTACGTACGTACGT'],
      "#{UNS}/#{id}/protospacer_adjacent_motif" => ["3' NGG"]
    )
  end

  test 'accepts na for some cells alongside perturbed cells' do
    values = perturb_field_values(format: 'h5ad').merge(
      'obs/genetic_perturbation_id' => %w[guide_a na],
      'obs/genetic_perturbation_strategy' => ['CRISPR knockout screen', 'no perturbations']
    )

    result = validate(values)

    assert_empty messages(result, 'extension.perturb.obs.id')
    assert_empty messages(result, 'extension.perturb.strategy')
  end

  test '"na" stands alone: never combined with identifiers' do
    values = perturb_field_values(format: 'h5ad').merge(
      'obs/genetic_perturbation_id' => ['guide_a || na', 'guide_a'],
      'obs/genetic_perturbation_strategy' => ['CRISPR knockout screen']
    )

    assert_includes messages(validate(values), 'extension.perturb.obs.id'),
                    '"na" must be the whole genetic_perturbation_id value, not combined with identifiers ("guide_a || na")'
  end

  test 'rejects na for every cell' do
    values = perturb_field_values(format: 'h5ad').merge(
      'obs/genetic_perturbation_id' => ['na'],
      'obs/genetic_perturbation_strategy' => ['no perturbations']
    )

    assert_includes messages(validate(values), 'extension.perturb.obs.id'),
                    'genetic_perturbation_id must not be "na" for all observations'
  end

  test 'requires no perturbations strategy when some ids are na' do
    values = perturb_field_values(format: 'h5ad').merge(
      'obs/genetic_perturbation_id' => %w[guide_a na],
      'obs/genetic_perturbation_strategy' => ['CRISPR knockout screen']
    )

    assert_match(/must be "no perturbations"/, messages(validate(values), 'extension.perturb.strategy').join)
  end

  test 'rejects no perturbations strategy when no id is na' do
    values = perturb_field_values(format: 'h5ad').merge(
      'obs/genetic_perturbation_strategy' => ['CRISPR knockout screen', 'no perturbations']
    )

    assert_match(/only for observations whose genetic_perturbation_id is "na"/,
                 messages(validate(values), 'extension.perturb.strategy').join)
  end

  test 'accepts control cells alongside targeting cells' do
    values = with_entry(perturb_field_values(format: 'h5ad'), 'guide_c', role: 'control').merge(
      'obs/genetic_perturbation_id' => %w[guide_a guide_c],
      'obs/genetic_perturbation_strategy' => ['CRISPR knockout screen', 'control']
    )

    assert_empty messages(validate(values), 'extension.perturb.obs.id')
  end

  test 'rejects control strategy when no referenced entry has role control' do
    values = perturb_field_values(format: 'h5ad').merge(
      'obs/genetic_perturbation_strategy' => ['CRISPR knockout screen', 'control']
    )

    assert_match(/no referenced genetic_perturbations entry has role "control"/,
                 messages(validate(values), 'extension.perturb.obs.id').join)
  end

  # schema_perturb.md: "If every perturbation referenced ... has the role "control", then the value MUST be
  # "control"."
  test 'requires control strategy when every referenced perturbation is a control (without tuples)' do
    values = with_entry(perturb_field_values(format: 'h5ad'), 'guide_c', role: 'control').merge(
      'obs/genetic_perturbation_id' => %w[guide_a guide_c],
      'obs/genetic_perturbation_strategy' => ['CRISPR knockout screen']
    )

    assert_match(/must be "control" for observations whose perturbations all have role "control", but no observation has it/,
                 messages(validate(values), 'extension.perturb.strategy').join)

    mixed = values.merge('obs/genetic_perturbation_id' => ['guide_a || guide_c'])
    assert_empty messages(validate(mixed), 'extension.perturb.strategy')
  end

  test 'skips region format when only the array marker is known' do
    values = perturb_field_values(format: 'h5ad').merge(
      "#{UNS}/guide_a/derived_genomic_regions" => ['__array__']
    )

    refute messages(validate(values), 'extension.perturb.uns').any? { |m| m.include?('invalid region format') }
  end

  test 'checks region format when values are extracted' do
    values = perturb_field_values(format: 'h5ad').merge(
      "#{UNS}/guide_a/derived_genomic_regions" => ['1:100-120(+)', 'bad-region']
    )

    region_errors = messages(validate(values), 'extension.perturb.uns').select { |m| m.include?('invalid region format') }
    assert_equal 1, region_errors.size
    assert_includes region_errors.first, 'bad-region'
  end

  # schema_perturb.md: "START and END MUST be unsigned integers without leading zeros. START MUST be >= 1
  # and END MUST be > START."
  test 'checks region coordinates, leading zeros and uniqueness' do
    regions = ['1:12345-12364(+)', 'MT:1-20(-)', '1:0-19(+)', '1:012-30(+)', '1:100-100(+)', '1:200-150(-)',
               'chr 1:5-24(+)', '1:12345-12364(+)']
    values = perturb_field_values(format: 'h5ad').merge("#{UNS}/guide_a/derived_genomic_regions" => regions)

    errors = messages(validate(values), 'extension.perturb.uns')

    assert_equal ['1:0-19(+)', '1:012-30(+)', 'chr 1:5-24(+)'],
                 errors.select { |m| m.include?('invalid region format') }.map { |m| m[/format: (\S+( \S+)?) \(expected/, 1] }
    assert_includes errors, 'genetic_perturbations[guide_a]/derived_genomic_regions: END must be greater than START in 1:100-100(+)'
    assert_includes errors, 'genetic_perturbations[guide_a]/derived_genomic_regions: END must be greater than START in 1:200-150(-)'
    assert_includes errors, 'genetic_perturbations[guide_a]/derived_genomic_regions must hold unique regions (repeated: 1:12345-12364(+))'
    refute errors.any? { |m| m.include?('MT:1-20(-)') }
  end

  # schema_perturb.md derived_genomic_regions: "SEQUENCE_ID MUST be one of the sequence names of the Ensembl
  # assembly" (the genome FASTA of the declared release); END beyond the sequence length cannot be a region of it.
  SequenceLookupStub = Struct.new(:list, :calls, keyword_init: true) do
    def genome_sequences_at_release(organism_term:, release:, assembly: nil)
      calls << [organism_term, release, assembly]
      list
    end
  end

  def validate_regions(regions, list)
    calls = []
    values = perturb_field_values(format: 'h5ad').merge(
      'uns/ensembl_release' => ['115'], 'uns/ensembl_assembly' => ['GRCh38'],
      "#{UNS}/guide_a/derived_genomic_regions" => regions
    )
    result = Scfair::PerturbExtensionValidator.new(
      field_values: values, format: 'h5ad', lookup: SequenceLookupStub.new(list: list, calls: calls)
    ).call
    [result, calls]
  end

  def human_sequences
    AsapData::EnsemblGenomeSequences::List.new(assembly: 'GRCh38', fasta: 'Homo_sapiens.GRCh38.dna.primary_assembly.fa.gz',
                                               lengths: { '1' => 248_956_422, 'MT' => 16_569 })
  end

  test 'checks region SEQUENCE_ID and END against the sequences of the declared assembly' do
    result, calls = validate_regions(['1:12345-12364(+)', 'MT:16500-16569(-)', 'chr1:5-24(+)', 'MT:16560-16570(+)',
                                      '1:100-100(+)'], human_sequences)

    errors = messages(result, 'extension.perturb.uns')
    assert_equal [%w[NCBITaxon:9606 115 GRCh38]], calls
    assert_includes errors, 'genetic_perturbations[guide_a]/derived_genomic_regions: chr1 is not a sequence name of ' \
                            'Homo_sapiens.GRCh38.dna.primary_assembly.fa.gz in chr1:5-24(+)'
    assert_includes errors, 'genetic_perturbations[guide_a]/derived_genomic_regions: END exceeds the length of MT (16569) ' \
                            'in MT:16560-16570(+)'
    assert_equal 3, errors.size, errors.inspect # the END <= START region is reported once, not checked against the list
    check = result[:valid_checks].find { |entry| entry[:field] == 'extension.perturb.derived_genomic_regions' }
    assert_equal 'passed', check[:status]
    assert_match(/SEQUENCE_ID and END of 4 derived_genomic_regions checked against the sequences of Homo_sapiens/, check[:message])
  end

  test 'a region may drop the chr prefix of an Ensembl sequence name that has one' do
    list = AsapData::EnsemblGenomeSequences::List.new(assembly: 'X1', fasta: 'X.fa.gz', lengths: { 'chr2' => 1_000 })
    result, = validate_regions(['2:10-29(+)', 'chr2:10-29(-)', 'chrchr2:10-29(+)'], list)

    assert_equal ['genetic_perturbations[guide_a]/derived_genomic_regions: chrchr2 is not a sequence name of X.fa.gz in chrchr2:10-29(+)'],
                 messages(result, 'extension.perturb.uns')
  end

  test 'region SEQUENCE_ID and END are not verified without a sequence list' do
    result, = validate_regions(['chr1:5-24(+)'], nil)

    assert_empty messages(result, 'extension.perturb.uns')
    check = result[:valid_checks].find { |entry| entry[:field] == 'extension.perturb.derived_genomic_regions' }
    assert_equal 'warning', check[:status]
    assert_match(/not verified: ASAP holds no Ensembl genome sequence list for NCBITaxon:9606, ensembl_release 115, ensembl_assembly GRCh38/,
                 check[:message])
  end

  test 'no region reference check without derived_genomic_regions' do
    result = validate(perturb_field_values(format: 'h5ad'))

    assert_nil result[:valid_checks].find { |entry| entry[:field] == 'extension.perturb.derived_genomic_regions' }
  end

  # intended_features: optional dict feature_id => gene_name (or feature_id) of the declared annotation.
  RemoteOrganismStub = Struct.new(:id)
  IntendedLookupStub = Struct.new(:genes, keyword_init: true) do
    def remote_organism_for_tax_id(_tax_id)
      RemoteOrganismStub.new(7)
    end

    def gene_statuses_at_release(organism_id:, release:, ensembl_ids:)
      ensembl_ids.index_with { |id| genes.key?(id) ? genes[id][:status] : :not_found }
    end

    def preload_release_gene_names(**); end

    def normalize_ensembl_id(value)
      value.to_s.sub(/\.\d+\z/, '')
    end

    def expected_feature_name(feature_reference:, index_id:, biotype:, release:)
      genes.dig(index_id, :name) || index_id
    end

    # The gene tables of the release are loaded for the genes flagged in_release (all by default).
    def gene_annotation_at_release(feature_reference:, ensembl_id:, release:)
      return nil if genes.dig(ensembl_id, :in_release) == false

      { biotype: 'protein_coding', chromosome: '17' }
    end
  end

  def validate_with_lookup(field_values, genes)
    Scfair::PerturbExtensionValidator.new(
      field_values: field_values,
      format: 'h5ad',
      lookup: IntendedLookupStub.new(genes: genes)
    ).call
  end

  test 'accepts intended_features matching the declared annotation' do
    values = perturb_field_values(format: 'h5ad').merge(
      'uns/ensembl_release' => ['115'],
      "#{UNS}/guide_a/intended_features/ENSG00000141510" => ['TP53'],
      "#{UNS}/guide_a/intended_features/ENSG00000290825" => ['ENSG00000290825']
    )
    genes = {
      'ENSG00000141510' => { status: :ok, name: 'TP53' },
      'ENSG00000290825' => { status: :ok, name: nil }
    }

    result = validate_with_lookup(values, genes)

    assert_empty result[:errors]
  end

  test 'checks intended_features keys and gene names' do
    values = perturb_field_values(format: 'h5ad').merge(
      'uns/ensembl_release' => ['115'],
      "#{UNS}/guide_a/intended_features/ENSG00000141510.18" => ['TP53'],
      "#{UNS}/guide_a/intended_features/ENSG00000012048" => ['brca1'],
      "#{UNS}/guide_a/intended_features/ENSG00000999999" => ['NOPE'],
      "#{UNS}/guide_a/intended_features/ENSG00000111111" => ['OLD1']
    )
    genes = {
      'ENSG00000012048' => { status: :ok, name: 'BRCA1' },
      'ENSG00000111111' => { status: :deprecated, name: 'OLD1' }
    }

    errors = messages(validate_with_lookup(values, genes), 'extension.perturb.uns')

    assert_includes errors, 'genetic_perturbations[guide_a]/intended_features[ENSG00000141510.18]: the version must be removed from Ensembl gene_id ENSG00000141510.18'
    assert_includes errors, 'genetic_perturbations[guide_a]/intended_features[ENSG00000012048] must be the gene_name "BRCA1" (found "brca1")'
    assert_includes errors, 'genetic_perturbations[guide_a]/intended_features[ENSG00000999999]: ENSG00000999999 is not a gene of NCBITaxon:9606 in ASAP reference genes'
    assert_includes errors, 'genetic_perturbations[guide_a]/intended_features[ENSG00000111111]: ENSG00000111111 is not in Ensembl release 115'
  end

  def warnings(result)
    Array(result[:warnings]).select { |entry| entry[:field] == 'extension.perturb.uns' }.map { |entry| entry[:message] }
  end

  # schema_perturb.md intended_features: "OPTIONAL. It is RECOMMENDED when role is "targeting"".
  test 'warns when a targeting perturbation has no intended_features' do
    targeting = with_entry(perturb_field_values(format: 'h5ad'), 'guide_b', role: 'targeting')
    result = validate(targeting)

    assert_empty messages(result, 'extension.perturb.uns')
    assert_includes warnings(result),
                    'genetic_perturbations[id]/intended_features is RECOMMENDED when role is "targeting": missing for guide_a, guide_b'
    assert_equal 'warning', result[:valid_checks].find { |entry| entry[:field] == 'extension.perturb.uns' }[:status]

    control = perturb_field_values(format: 'h5ad', role: 'control', strategy: 'control')
    assert_empty warnings(validate(control))
    with_features = perturb_field_values(format: 'h5ad').merge("#{UNS}/guide_a/intended_features/FBgn0003996" => ['w'])
    refute warnings(validate(with_features)).any? { |m| m.include?('RECOMMENDED') }
  end

  test 'the extension validator reports the perturb warnings' do
    result = Scfair::SchemaExtensionValidator.new(field_values: perturb_field_values(format: 'h5ad'), format: 'h5ad').call

    assert result[:warnings].any? { |entry| entry[:field] == 'extension.perturb.uns' && entry[:message].include?('RECOMMENDED') }
  end

  test 'intended_features are reported as not verified when ASAP lacks the annotation' do
    features = { "#{UNS}/guide_a/intended_features/ENSG00000141510" => ['TP53'] }
    genebuild = perturb_field_values(format: 'h5ad').merge(features).merge('uns/ensembl_release' => ['2023_03'])
    result = validate_with_lookup(genebuild, { 'ENSG00000141510' => { status: :ok, name: 'TP53' } })
    assert_empty result[:errors]
    assert warnings(result).any? { |m| m.match?(/1 intended_features entry not verified .*genebuild date/) }

    no_organism = Class.new(IntendedLookupStub) { def remote_organism_for_tax_id(_tax_id) = nil }
    release = perturb_field_values(format: 'h5ad').merge(features).merge('uns/ensembl_release' => ['115'])
    result = Scfair::PerturbExtensionValidator.new(field_values: release, format: 'h5ad', lookup: no_organism.new(genes: {})).call
    assert warnings(result).any? { |m| m.include?('ASAP has no reference genes for NCBITaxon:9606') }

    unavailable = { 'ENSG00000141510' => { status: :unavailable } }
    assert warnings(validate_with_lookup(release, unavailable)).any? { |m| m.include?('ASAP reference gene database unavailable') }

    current_names = { 'ENSG00000141510' => { status: :ok, name: 'TP53', in_release: false } }
    result = validate_with_lookup(release, current_names)
    assert_empty result[:errors]
    assert warnings(result).any? { |m| m.include?("1 intended_features gene name compared with ASAP's current gene names") }

    verified = validate_with_lookup(release, { 'ENSG00000141510' => { status: :ok, name: 'TP53' } })
    assert_empty warnings(verified)
  end

  test 'intended_features is an allowed entry key and must be a dict' do
    values = perturb_field_values(format: 'h5ad').merge("#{UNS}/guide_a/intended_features/FBgn0003996" => ['w'])
    refute messages(validate(values), 'extension.perturb.uns').any? { |m| m.include?('unexpected key') }

    scalar = perturb_field_values(format: 'h5ad').merge("#{UNS}/guide_a/intended_features" => ['TP53'])
    errors = messages(validate(scalar), 'extension.perturb.uns')
    assert_includes errors, 'genetic_perturbations[guide_a]/intended_features must be a dict of feature_id => gene name'
    refute errors.any? { |m| m.include?('unexpected key') }
  end
end
