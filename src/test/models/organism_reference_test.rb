# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'

# Organism.reference_for_tax_id / pick_reference: several organisms rows can share an NCBI tax_id (Ensembl strain
# and breed databases, renamed databases, obsolete rows); the scFAIR checks must pick the same row every time.
class OrganismReferenceTest < ActiveSupport::TestCase
  def organism(id, ensembl_db_name, release, obsolete: false, name: nil)
    Organism.new(id: id, name: name || ensembl_db_name.to_s, tax_id: 10_090, ensembl_db_name: ensembl_db_name,
                 latest_ensembl_release: release, obsolete: obsolete)
  end

  test 'the species database comes before its strain databases, whatever the ids' do
    rows = [organism(1, 'mus_musculus_balbcj', 115), organism(2, 'mus_musculus_c57bl6nj', 115),
            organism(3, 'mus_musculus', 115)]

    assert_equal 'mus_musculus', Organism.pick_reference(rows).ensembl_db_name
    assert_equal 'mus_musculus', Organism.pick_reference(rows.reverse).ensembl_db_name
  end

  test 'a breed database name that extends the species name loses to the species database' do
    rows = [organism(1, 'canis_lupus_familiarisbasenji', 115), organism(2, 'canis_lupus_familiaris', 115),
            organism(3, 'canis_lupus_familiarisboxer', 115)]

    assert_equal 'canis_lupus_familiaris', Organism.pick_reference(rows).ensembl_db_name
  end

  test 'an obsolete row comes after a current one, and an older release after a newer one' do
    obsolete = organism(1, 'mus_musculus', 115, obsolete: true)
    strain = organism(2, 'mus_musculus_balbcj', 115)
    assert_equal strain, Organism.pick_reference([obsolete, strain])

    renamed_old = organism(3, 'canis_familiaris', 97)
    renamed_new = organism(4, 'canis_lupus_familiaris', 115)
    assert_equal renamed_new, Organism.pick_reference([renamed_old, renamed_new])
  end

  test 'rows without an Ensembl database or release come last; equal rows fall back to the lowest id' do
    manual = organism(1, nil, nil, name: 'Mus musculus')
    ensembl = organism(2, 'mus_musculus', 115)
    assert_equal ensembl, Organism.pick_reference([manual, ensembl])

    assert_equal 5, Organism.pick_reference([organism(7, nil, nil), organism(5, nil, nil)]).id
    assert_nil Organism.pick_reference([])
  end

  test 'records without an obsolete attribute (asap_data organisms) are ordered the same way' do
    remote = Struct.new(:id, :ensembl_db_name, :latest_ensembl_release)
    rows = [remote.new(1, 'mus_musculus_balbcj', 115), remote.new(2, 'mus_musculus', 115)]

    assert_equal 2, Organism.pick_reference(rows).id
    assert_equal 2, Scfair::EnsemblReferenceLookup.allocate.send(:prefer_reference_organism, rows).id
  end

  test 'reference_for_tax_id and the organism label check use the reference row of the tax_id' do
    tax_id = 900_000_000 + SecureRandom.random_number(90_000_000)
    # Created first, so the lowest ids: the strain and an obsolete copy of the species row.
    register_for_test_cleanup(
      Organism.create!(name: 'Mus musculus BALB/cJ', tax_id: tax_id, ensembl_db_name: 'mus_musculus_balbcj',
                       latest_ensembl_release: 115),
      Organism.create!(name: 'Mus musculus (old)', tax_id: tax_id, ensembl_db_name: 'mus_musculus',
                       latest_ensembl_release: 110, obsolete: true)
    )
    reference = register_for_test_cleanup(
      Organism.create!(name: 'Mus musculus', tax_id: tax_id, ensembl_db_name: 'mus_musculus', latest_ensembl_release: 115)
    )

    assert_equal reference, Organism.reference_for_tax_id(tax_id)
    assert_equal reference, Organism.reference_for_tax_id(tax_id.to_s)
    assert_nil Organism.reference_for_tax_id(0)

    check = lambda do |label|
      Scfair::OrganismLabelPairValidator.new(
        field_values: { 'uns/organism_ontology_term_id' => ["NCBITaxon:#{tax_id}"], 'uns/organism' => [label] },
        format: 'h5ad'
      ).call
    end
    # Without an NCBI taxonomy row the expected label is the organisms name of the reference row.
    Scfair::OrganismLabelPairValidator.stub(:ncbi_scientific_name, ->(_tax_id) { nil }) do
      assert_empty check.call('Mus musculus')[:errors]
      assert_includes check.call('Mus musculus BALB/cJ')[:errors].first[:message], 'expected "Mus musculus"'
    end
  end
end
