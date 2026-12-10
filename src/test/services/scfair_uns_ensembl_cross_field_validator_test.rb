# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

class ScfairUnsEnsemblCrossFieldValidatorTest < TestBaseWithoutFixtures
  AssemblyStub = Struct.new(:name, :first_ensembl_release, :latest_ensembl_release, keyword_init: true)

  LookupStub = Struct.new(:remote_available, :assemblies, keyword_init: true) do
    def remote_available?
      remote_available
    end

    def assemblies_for_tax_id(_tax_id)
      assemblies
    end

    def release_supported_by_organism?(_tax_id, release)
      assemblies.any? do |assembly|
        release >= assembly.first_ensembl_release.to_i &&
          (assembly.latest_ensembl_release.blank? || release <= assembly.latest_ensembl_release.to_i)
      end
    end

    def matching_assemblies(assemblies, reported_name, release: nil)
      assemblies.select do |assembly|
        assembly.name == reported_name &&
          (release.blank? || (release >= assembly.first_ensembl_release && release <= assembly.latest_ensembl_release))
      end
    end

    def assembly_matches_name?(assemblies, reported_name)
      assemblies.any? { |assembly| assembly.name == reported_name }
    end
  end

  test 'passes when release is supported by organism assemblies' do
    lookup = LookupStub.new(
      remote_available: true,
      assemblies: [AssemblyStub.new(name: 'GRCh38.p14', first_ensembl_release: 110, latest_ensembl_release: 115)]
    )
    result = Scfair::UnsEnsemblCrossFieldValidator.new(
      field_values: {
        'uns/organism_ontology_term_id' => ['NCBITaxon:9606'],
        'uns/ensembl_release' => ['114']
      },
      format: 'h5ad',
      lookup: lookup
    ).call

    check = result[:valid_checks].find { |entry| entry[:field] == 'cross-field.uns_ensembl.release' }
    assert_equal 'passed', check[:status]
  end

  test 'fails when assembly does not match release' do
    lookup = LookupStub.new(
      remote_available: true,
      assemblies: [AssemblyStub.new(name: 'GRCh38.p14', first_ensembl_release: 110, latest_ensembl_release: 112)]
    )
    result = Scfair::UnsEnsemblCrossFieldValidator.new(
      field_values: {
        'uns/organism_ontology_term_id' => ['NCBITaxon:9606'],
        'uns/ensembl_release' => ['114'],
        'uns/ensembl_assembly' => ['GRCh38.p14']
      },
      format: 'h5ad',
      lookup: lookup
    ).call

    assert result[:errors].any? { |entry| entry[:field] == 'cross-field.uns_ensembl.assembly' }
  end

  # schema.md: a species only on the new Ensembl platform declares a genebuild date and an assembly
  # accession, which ASAP reference assemblies (numbered releases, Ensembl names) cannot match: not
  # verified, a warning (maintainer decision 8).
  test 'warns not verified for a genebuild date and an assembly accession' do
    lookup = LookupStub.new(
      remote_available: true,
      assemblies: [AssemblyStub.new(name: 'GRCh38.p14', first_ensembl_release: 110, latest_ensembl_release: 115)]
    )
    result = Scfair::UnsEnsemblCrossFieldValidator.new(
      field_values: {
        'uns/organism_ontology_term_id' => ['NCBITaxon:9606'],
        'uns/ensembl_release' => ['2023_03'],
        'uns/ensembl_assembly' => ['GCA_000001405.29']
      },
      format: 'h5ad',
      lookup: lookup
    ).call

    assert_empty result[:errors]
    %w[release assembly].each do |name|
      check = result[:valid_checks].find { |entry| entry[:field] == "cross-field.uns_ensembl.#{name}" }
      assert_equal 'warning', check[:status]
      assert_match(/Organism compatibility not verified: ensembl_release is a genebuild date/, check[:message])
    end
  end

  test 'warns not verified when ASAP has no assemblies for the organism or no reference database' do
    field_values = {
      'uns/organism_ontology_term_id' => ['NCBITaxon:7227'],
      'uns/ensembl_release' => ['114'],
      'uns/ensembl_assembly' => ['BDGP6.46']
    }
    run = ->(lookup) { Scfair::UnsEnsemblCrossFieldValidator.new(field_values: field_values, format: 'h5ad', lookup: lookup).call }

    no_assemblies = run.call(LookupStub.new(remote_available: true, assemblies: []))
    assert_empty no_assemblies[:errors]
    %w[release assembly].each do |name|
      check = no_assemblies[:valid_checks].find { |entry| entry[:field] == "cross-field.uns_ensembl.#{name}" }
      assert_equal 'warning', check[:status]
      assert_equal 'Organism compatibility not verified: no assemblies in ASAP for NCBITaxon:7227', check[:message]
    end

    no_database = run.call(LookupStub.new(remote_available: false, assemblies: []))
    check = no_database[:valid_checks].find { |entry| entry[:field] == 'cross-field.uns_ensembl.release' }
    assert_equal 'warning', check[:status]
    assert_match(/ASAP reference assemblies unavailable/, check[:message])
  end

  test 'skips when ensembl_release or the organism is not set' do
    result = Scfair::UnsEnsemblCrossFieldValidator.new(
      field_values: { 'uns/ensembl_assembly' => ['GRCh38.p14'] }, format: 'h5ad',
      lookup: LookupStub.new(remote_available: true, assemblies: [])
    ).call

    assert_equal %w[skipped skipped], result[:valid_checks].map { |entry| entry[:status] }
  end
end
