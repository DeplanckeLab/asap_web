# frozen_string_literal: true

require_relative 'test_base_without_fixtures'
require 'minitest/mock'
require_relative 'fake_uniprot'

class ScfairExperimentalConditionTermsTest < TestBaseWithoutFixtures
  KEY = Scfair::ObsCombinations::KEY
  COLUMNS = %w[experimental_condition_ontology_term_id experimental_condition perturbation_types].freeze

  # EFO:0002757 (high fat diet) is under EFO:0002755 (diet); CHEBI:25000 under CHEBI:50906 (role); CHEBI:16412
  # (lipopolysaccharide) under CHEBI:24431 (chemical entity). Without ChEBI (chebi_loaded false), CHEBI terms are not
  # in ASAP.
  LineageStub = Struct.new(:edges, :chebi_loaded) do
    def exists?(term) = chebi_loaded || !term.start_with?('CHEBI:')
    def ontology_loaded_for?(term) = exists?(term)
    def descendant_of?(term, root) = edges.include?([term, root])
    def descent(term, root, include_self: false) = ((include_self && term == root) || descendant_of?(term, root) ? :yes : :no)
  end
  EDGES = [%w[EFO:0002757 EFO:0002755], %w[CHEBI:25000 CHEBI:50906], %w[CHEBI:16412 CHEBI:24431]].freeze

  # UniProt accessions are looked up at rest.uniprot.org (round 3); the tests answer from FakeUniprot.
  def with_uniprot(transport = FakeUniprot::Transport.new, &block)
    Scfair::UniprotAccessionLookup.stub(:new, Scfair::UniprotAccessionLookup.new(transport: transport, cache: nil), &block)
  end

  def validate(ids, rows: nil, types: ['chemical'], uniprot: FakeUniprot::Transport.new, chebi_loaded: true)
    values = {
      Scfair::Rules.metadata_column_list_key('obs') => COLUMNS,
      'obs/experimental_condition_ontology_term_id' => ids,
      'obs/experimental_condition' => ids.map { |id| id == 'na' ? 'na' : 'label' },
      'obs/perturbation_types' => types
    }
    values[KEY] = { 'experimental_condition' => { 'columns' => COLUMNS, 'rows' => rows } } if rows
    with_uniprot(uniprot) do
      Scfair::OntologyLineageResolver.stub(:new, LineageStub.new(EDGES, chebi_loaded)) do
        Scfair::ExperimentalConditionValidator.new(field_values: values, format: 'h5ad').call
      end
    end
  end

  def check(result, name)
    result[:valid_checks].find { |c| c[:field] == "obs.experimental_condition.#{name}" }
  end

  test 'accepts chemical, protein, antibody, diet and temperature terms' do
    result = validate(['CHEBI:16412 || EFO:0001702 || EFO:0002757', 'na'])
    assert_equal 'passed', check(result, 'terms')[:status], result[:errors].inspect

    # Active UniProtKB accessions (Swiss-Prot, TrEMBL, an isoform) pass, all looked up in one batch per kind.
    transport = FakeUniprot::Transport.new
    result = validate(['CHEBI:16412 || EFO:0001702 || EFO:0002757 || anti-uniprot:Q99467 || uniprot:P05112',
                       'uniprot:A0A0A0MS99 || uniprot:P05112-2', 'na'], uniprot: transport)
    assert_equal 'passed', check(result, 'terms')[:status], result[:errors].inspect
    assert_equal 2, transport.requests.size, 'one request for the accessions, one for the isoform'
  end

  # Round 3, decision 5: an unknown or inactive UniProt accession is an error; a secondary accession names the entry
  # it was merged into.
  test 'rejects unknown, deleted and secondary UniProt accessions' do
    result = validate(['uniprot:C9Z9Z9Z9Z9', 'uniprot:A0A008APQ8', 'anti-uniprot:Q14630', 'uniprot:P05112'],
                      types: ['protein'])
    terms = check(result, 'terms')
    assert_equal 'failed', terms[:status]
    assert_includes terms[:message], 'uniprot:C9Z9Z9Z9Z9: no UniProtKB entry has this accession'
    assert_includes terms[:message], 'uniprot:A0A008APQ8: an inactive (deleted) UniProtKB accession (Not part of a reference proteome)'
    assert_includes terms[:message], 'anti-uniprot:Q14630: a secondary accession, merged into UniProtKB P05112 (use anti-uniprot:P05112)'
    refute_includes terms[:message], 'uniprot:P05112:'
  end

  test 'UniProt accessions are not verified when rest.uniprot.org cannot be reached' do
    result = validate(['CHEBI:16412 || anti-uniprot:Q99467 || uniprot:P05112', 'na'], uniprot: FakeUniprot::Unreachable.new)
    terms = check(result, 'terms')
    assert_equal 'warning', terms[:status]
    assert_includes terms[:message], 'not verified: UniProt accessions checked for format only (rest.uniprot.org could not be reached): ' \
                                     'anti-uniprot:Q99467, uniprot:P05112'
    refute result[:errors].any? { |entry| entry[:field] == 'obs.experimental_condition.terms' }
  end

  # Maintainer decision 8: CHEBI terms where ChEBI is not loaded in ASAP and EFO terms where EFO is not loaded are not
  # verified (warning); an EFO term ASAP does not know may be a diet term, so "diet" is accepted for it.
  test 'CHEBI and EFO terms not loaded in ASAP are not verified' do
    partial = Struct.new(:loaded) do
      def exists?(term) = loaded.include?(term)
      def ontology_loaded_for?(_term) = false
      def descendant_of?(_term, _root) = false
    end
    values = {
      Scfair::Rules.metadata_column_list_key('obs') => COLUMNS,
      'obs/experimental_condition_ontology_term_id' => ['CHEBI:16412 || EFO:9999999', 'CHEBI:24431'],
      'obs/experimental_condition' => ['label || label', 'label'],
      'obs/perturbation_types' => ['chemical || diet', 'chemical']
    }
    result = Scfair::OntologyLineageResolver.stub(:new, partial.new([])) do
      Scfair::ExperimentalConditionValidator.new(field_values: values, format: 'h5ad').call
    end
    terms = check(result, 'terms')
    assert_equal 'failed', terms[:status], 'a forbidden CHEBI term is still an error'
    assert_includes terms[:message], 'CHEBI:24431 is a CHEBI term that MUST NOT be used'

    values['obs/experimental_condition_ontology_term_id'] = ['CHEBI:16412 || EFO:9999999']
    values['obs/experimental_condition'] = ['label || label']
    values['obs/perturbation_types'] = ['chemical || diet']
    values[KEY] = { 'experimental_condition' => { 'columns' => COLUMNS, 'rows' => [['CHEBI:16412 || EFO:9999999', 'label || label', 'chemical || diet', 3]] } }
    result = Scfair::OntologyLineageResolver.stub(:new, partial.new([])) do
      Scfair::ExperimentalConditionValidator.new(field_values: values, format: 'h5ad').call
    end
    terms = check(result, 'terms')
    assert_equal 'warning', terms[:status]
    assert_includes terms[:message], 'ChEBI not loaded in ASAP, CHEBI terms checked for format and excluded terms only: CHEBI:16412'
    assert_includes terms[:message], 'EFO not loaded in ASAP, EFO terms other than the diet and temperature terms named by ' \
                                     'the schema not checked: EFO:9999999'
    assert_equal 'passed', check(result, 'perturbation_type_derivation')[:status], result[:errors].inspect
    assert_empty result[:errors]
  end

  test 'rejects forbidden CHEBI terms, forbidden branches, other EFO terms and unknown prefixes' do
    result = validate(['CHEBI:24431', 'CHEBI:25000', 'EFO:0000001', 'MONDO:0000001', 'uniprot:not-an-accession', 'na'])
    message = check(result, 'terms')[:message]

    assert_equal 'failed', check(result, 'terms')[:status]
    assert_includes message, 'CHEBI:24431 is a CHEBI term that MUST NOT be used'
    assert_includes message, 'CHEBI:25000 is under CHEBI:50906'
    assert_includes message, 'EFO:0000001: EFO terms must be diet'
    assert_includes message, 'MONDO:0000001: not a CHEBI, UniProt'
    assert_includes message, 'uniprot:not-an-accession: not a UniProt accession'
  end

  test 'rejects na combined with condition terms' do
    result = validate(['CHEBI:16412 || na'])

    assert_match(/cannot be combined/, check(result, 'terms')[:message])
  end

  test 'perturbation_types must match the condition terms of each cell' do
    good = validate(%w[CHEBI:16412 EFO:0002757 na], rows: [
      ['CHEBI:16412', 'lipopolysaccharide', 'chemical', 5],
      ['CHEBI:16412 || EFO:0002757', 'lipopolysaccharide || high fat diet', 'chemical || diet || genetic', 2],
      ['na', 'na', 'no perturbations', 3],
      ['na', 'na', 'genetic', 1]
    ])
    assert_equal 'passed', check(good, 'perturbation_type_derivation')[:status], good[:errors].inspect

    bad = validate(%w[CHEBI:16412 EFO:0001702 na], rows: [
      ['CHEBI:16412', 'lipopolysaccharide', 'diet', 5],
      ['EFO:0001702', 'temperature', 'no perturbations', 2],
      ['na', 'na', 'chemical', 3]
    ])
    message = check(bad, 'perturbation_type_derivation')[:message]
    assert_equal 'failed', check(bad, 'perturbation_type_derivation')[:status]
    assert_includes message, 'missing chemical; unexpected diet'
    assert_includes message, 'EFO:0001702 with "no perturbations"'
  end

  test 'without combinations only checks that required types appear somewhere' do
    ok = validate(%w[CHEBI:16412 na], types: ['chemical', 'no perturbations'])
    assert_equal 'passed', check(ok, 'perturbation_type_derivation')[:status]

    missing = validate(%w[CHEBI:16412 na], types: ['no perturbations'])
    assert_match(/no observation lists chemical/, check(missing, 'perturbation_type_derivation')[:message])
  end

  test 'accepts EFO:0002756 fasting as a diet term that requires "diet"' do
    ok = validate(%w[EFO:0002756 na], rows: [['EFO:0002756', 'fasting', 'diet', 4], ['na', 'na', 'no perturbations', 2]])
    assert_equal 'passed', check(ok, 'terms')[:status], ok[:errors].inspect
    assert_equal 'passed', check(ok, 'perturbation_type_derivation')[:status], ok[:errors].inspect

    missing = validate(%w[EFO:0002756], rows: [['EFO:0002756', 'fasting', 'no perturbations', 4]])
    assert_equal 'failed', check(missing, 'perturbation_type_derivation')[:status]
  end

  # Names of the terms loaded in ASAP; UniProt terms are not loaded (nil), and CHEBI terms only with chebi_loaded.
  NAMES = { 'EFO:0002757' => 'high fat diet', 'EFO:0001702' => 'temperature' }.freeze

  def validate_labels(rows, uniprot: FakeUniprot::Transport.new, chebi_loaded: true)
    lookup = ->(identifier) { NAMES.key?(identifier) ? Struct.new(:name).new(NAMES[identifier]) : nil }
    CellOntologyTerm.stub(:active_original_by_identifier, lookup) do
      validate(rows.map(&:first).uniq, rows: rows, uniprot: uniprot, chebi_loaded: chebi_loaded)
    end
  end

  test 'experimental_condition labels name each term in the same order' do
    ok = validate_labels([
      ['EFO:0001702 || EFO:0002757', 'temperature || high fat diet', 'diet || temperature', 3],
      ['na', 'na', 'no perturbations', 2]
    ])
    assert_equal 'passed', check(ok, 'label_values')[:status], ok[:errors].inspect

    # ChEBI not loaded in ASAP: the CHEBI names are not verified (a warning). UniProt names are the UniProtKB entry
    # names, "anti-" for an antibody (round 3).
    rows = [
      ['CHEBI:16412 || EFO:0002757 || anti-uniprot:Q99467 || uniprot:P05112',
       'lipopolysaccharide || high fat diet || anti-CD180_HUMAN || IL4_HUMAN', 'chemical || diet || protein', 3],
      ['na', 'na', 'no perturbations', 2]
    ]
    unverified = validate_labels(rows, chebi_loaded: false)
    label_values = check(unverified, 'label_values')
    assert_equal 'warning', label_values[:status], unverified[:errors].inspect
    assert_includes label_values[:message], 'names not verified (ontology not loaded in ASAP, or rest.uniprot.org not ' \
                                            'reachable): CHEBI:16412'
    refute_match(/uniprot:/, label_values[:message])

    # UniProt unreachable: the UniProt names are not verified either.
    offline = check(validate_labels(rows, uniprot: FakeUniprot::Unreachable.new, chebi_loaded: false), 'label_values')
    assert_equal 'warning', offline[:status]
    assert_includes offline[:message], 'CHEBI:16412, anti-uniprot:Q99467, uniprot:P05112'

    wrong_names = validate_labels([
      ['uniprot:P05112', 'IL4', 'protein', 1],
      ['anti-uniprot:Q99467', 'anti-CD180', 'protein', 1],
      ['uniprot:P05112-2', 'IL4_HUMAN', 'protein', 1],
      ['uniprot:C9Z9Z9Z9Z9', 'whatever', 'protein', 1]
    ])
    message = check(wrong_names, 'label_values')[:message]
    assert_equal 'failed', check(wrong_names, 'label_values')[:status]
    assert_includes message, 'uniprot:P05112: expected the UniProtKB entry name "IL4_HUMAN", got "IL4"'
    assert_includes message, 'anti-uniprot:Q99467: expected the UniProtKB entry name "anti-CD180_HUMAN", got "anti-CD180"'
    refute_includes message, 'P05112-2'
    refute_includes message, 'C9Z9Z9Z9Z9', 'an unknown accession is reported by the terms check, not the names check'

    bad = validate_labels([
      ['CHEBI:16412 || EFO:0002757', 'lipopolysaccharide', 'chemical || diet', 1],
      ['anti-uniprot:Q99467', 'CD180_HUMAN', 'protein', 1],
      ['EFO:0001702', 'heat', 'temperature', 1],
      ['CHEBI:16412', 'na', 'chemical', 1]
    ])
    message = check(bad, 'label_values')[:message]
    assert_equal 'failed', check(bad, 'label_values')[:status]
    assert_includes message, 'has 2 terms but "lipopolysaccharide" has 1 name'
    assert_includes message, 'anti-uniprot:Q99467: the antibody name MUST start with "anti-"'
    assert_includes message, 'EFO:0001702: expected "temperature", got "heat"'
    assert_includes message, '(and 1 more)'
  end

  GENETIC_COLUMNS = %w[genetic_perturbation_id genetic_perturbation_strategy perturbation_types].freeze

  def validate_genetic(types:, genetic_rows: nil)
    columns = COLUMNS + (genetic_rows ? %w[genetic_perturbation_id genetic_perturbation_strategy] : [])
    values = {
      Scfair::Rules.metadata_column_list_key('obs') => columns,
      'obs/experimental_condition_ontology_term_id' => %w[CHEBI:16412 na],
      'obs/experimental_condition' => %w[lipopolysaccharide na],
      'obs/perturbation_types' => types
    }
    values[KEY] = { 'genetic_perturbation' => { 'columns' => GENETIC_COLUMNS, 'rows' => genetic_rows } } if genetic_rows
    with_uniprot do
      Scfair::OntologyLineageResolver.stub(:new, LineageStub.new(EDGES, true)) do
        Scfair::ExperimentalConditionValidator.new(field_values: values, format: 'h5ad').call
      end
    end
  end

  test '"genetic" requires a genetic_perturbation_id that is not "na" on the same observation' do
    absent = validate_genetic(types: ['chemical || genetic', 'no perturbations'])
    assert_equal 'failed', check(absent, 'genetic_type')[:status]
    assert_includes check(absent, 'genetic_type')[:message], 'genetic_perturbation_id is absent'

    ok = validate_genetic(types: ['chemical || genetic', 'genetic', 'no perturbations'], genetic_rows: [
      ['P1', 'CRISPR knockout screen', 'chemical || genetic', 3],
      ['P1', 'CRISPR knockout screen', 'genetic', 2],
      ['na', 'no perturbations', 'no perturbations', 1]
    ])
    assert_equal 'passed', check(ok, 'genetic_type')[:status], ok[:errors].inspect

    na_genetic = validate_genetic(types: ['genetic', 'no perturbations'], genetic_rows: [
      ['P1', 'CRISPR knockout screen', 'genetic', 2],
      ['na', 'no perturbations', 'genetic', 1]
    ])
    assert_equal 'failed', check(na_genetic, 'genetic_type')[:status]
    assert_includes check(na_genetic, 'genetic_type')[:message], 'genetic_perturbation_id="na" with "genetic"'

    # Column present but no per-cell pairing (older extract): not checkable.
    values = {
      Scfair::Rules.metadata_column_list_key('obs') => COLUMNS + %w[genetic_perturbation_id],
      'obs/experimental_condition_ontology_term_id' => %w[CHEBI:16412],
      'obs/experimental_condition' => %w[lipopolysaccharide],
      'obs/genetic_perturbation_id' => %w[P1 na],
      'obs/perturbation_types' => ['chemical || genetic']
    }
    no_pairing = Scfair::OntologyLineageResolver.stub(:new, LineageStub.new(EDGES, true)) do
      Scfair::ExperimentalConditionValidator.new(field_values: values, format: 'h5ad').call
    end
    assert_equal 'skipped', check(no_pairing, 'genetic_type')[:status]
  end
end
