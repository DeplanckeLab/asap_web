# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

class ScfairObsLabelPairConstraintEvaluatorTest < TestBaseWithoutFixtures
  test 'validates label pairs from row-aligned extraction without separate label column key' do
    field_values = {
      'obs/assay_ontology_term_id' => ['EFO:0009899'],
      'obs/assay_ontology_term_id#label_pairs' => ['EFO:0009899 || 10x 3 prime v3']
    }

    term = Struct.new(:name).new('10x 3 prime v3')
    CellOntologyTerm.stub(:active_original_by_identifier, ->(_identifier) { term }) do
      result = Scfair::ObsLabelPairConstraintEvaluator.new(field_values: field_values, format: 'h5ad').call
      label_pair = result[:valid_checks].find { |check| check[:field] == 'obs.label_pairs.assay_ontology_term_id' }

      assert_equal 'passed', label_pair[:status]
      refute result[:errors].any? { |entry| entry[:field] == 'obs.label_pairs.assay_ontology_term_id' }
    end
  end

  test 'validates label pairs from row-aligned extraction not sorted unique lists' do
    field_values = {
      'obs/cell_type_ontology_term_id' => %w[CL:0000037 CL:0008065],
      'obs/cell_type' => ['GABAergic neuron', 'hematopoietic stem cell'],
      'obs/cell_type_ontology_term_id#label_pairs' => [
        'CL:0000037 || hematopoietic stem cell',
        'CL:0008065 || GABAergic neuron'
      ]
    }

    term1 = Struct.new(:name).new('hematopoietic stem cell')
    term2 = Struct.new(:name).new('GABAergic neuron')
    lookup = {
      'CL:0000037' => term1,
      'CL:0008065' => term2
    }

    CellOntologyTerm.stub(:active_original_by_identifier, ->(identifier) { lookup[identifier] }) do
      result = Scfair::ObsLabelPairConstraintEvaluator.new(field_values: field_values, format: 'h5ad').call
      label_pair = result[:valid_checks].find { |check| check[:field] == 'obs.label_pairs.cell_type_ontology_term_id' }

      assert_equal 'passed', label_pair[:status]
      refute result[:errors].any? { |entry| entry[:field].to_s.include?('label_pair') }
    end
  end

  test 'sorted unique id and label lists produce label_pair mismatch without pair extraction' do
    field_values = {
      'obs/cell_type_ontology_term_id' => %w[CL:0000037 CL:0008065],
      'obs/cell_type' => ['GABAergic neuron', 'hematopoietic stem cell']
    }

    term1 = Struct.new(:name).new('hematopoietic stem cell')
    term2 = Struct.new(:name).new('GABAergic neuron')
    lookup = {
      'CL:0000037' => term1,
      'CL:0008065' => term2
    }

    CellOntologyTerm.stub(:active_original_by_identifier, ->(identifier) { lookup[identifier] }) do
      result = Scfair::ObsLabelPairConstraintEvaluator.new(field_values: field_values, format: 'h5ad').call

      assert result[:errors].any? { |entry| entry[:message].to_s.include?('ID/label mismatch for CL:0000037') }
      label_pair = result[:valid_checks].find { |check| check[:field] == 'obs.label_pairs.cell_type_ontology_term_id' }
      assert_equal 'failed', label_pair[:status]
    end
  end

  test 'skips check when ontology id field is not present' do
    result = Scfair::ObsLabelPairConstraintEvaluator.new(field_values: {}, format: 'h5ad').call

    assay = result[:valid_checks].find { |check| check[:field] == 'obs.label_pairs.assay_ontology_term_id' }
    assert_equal 'skipped', assay[:status]
    assert_empty result[:errors]
  end

  test 'fails when paired label column is missing' do
    result = Scfair::ObsLabelPairConstraintEvaluator.new(
      field_values: { 'obs/assay_ontology_term_id' => ['EFO:0009899'] },
      format: 'h5ad'
    ).call

    assert result[:errors].any? { |entry| entry[:field] == 'obs.label_pairs.assay_ontology_term_id' }
    assert_match(/Paired label column obs\/assay is required when obs\/assay_ontology_term_id is present/, result[:errors].first[:message])
  end

  test 'validates multi-value tissue label pairs term by term' do
    field_values = {
      'obs/tissue_ontology_term_id' => ['FBbt:00000015 || FBbt:00000020'],
      'obs/tissue' => ['thorax || abdomen'],
      'obs/tissue_ontology_term_id#label_pairs' => ['FBbt:00000015 || FBbt:00000020 || thorax || abdomen']
    }
    lookup = {
      'FBbt:00000015' => Struct.new(:name).new('thorax'),
      'FBbt:00000020' => Struct.new(:name).new('abdomen')
    }

    CellOntologyTerm.stub(:active_original_by_identifier, ->(identifier) { lookup[identifier] }) do
      result = Scfair::ObsLabelPairConstraintEvaluator.new(field_values: field_values, format: 'h5ad').call
      label_pair = result[:valid_checks].find { |check| check[:field] == 'obs.label_pairs.tissue_ontology_term_id' }

      assert_equal 'passed', label_pair[:status]
      refute result[:errors].any? { |entry| entry[:field].to_s.include?('label_pair') }
    end
  end

  # load_ontologies stored Cellosaurus names with the space after "name:" (" HeLa") until it was fixed.
  test 'compares Cellosaurus labels with the stored name stripped' do
    field_values = {
      'obs/tissue_ontology_term_id' => ['CVCL_0030'],
      'obs/tissue_ontology_term_id#label_pairs' => ['CVCL_0030 || HeLa']
    }
    term = Struct.new(:name).new(' HeLa')

    CellOntologyTerm.stub(:active_original_by_identifier, ->(_identifier) { term }) do
      result = Scfair::ObsLabelPairConstraintEvaluator.new(field_values: field_values, format: 'h5ad').call
      label_pair = result[:valid_checks].find { |check| check[:field] == 'obs.label_pairs.tissue_ontology_term_id' }
      assert_equal 'passed', label_pair[:status]

      field_values['obs/tissue_ontology_term_id#label_pairs'] = ['CVCL_0030 || Hela']
      result = Scfair::ObsLabelPairConstraintEvaluator.new(field_values: field_values, format: 'h5ad').call
      message = result[:errors].map { |entry| entry[:message] }.join(' ')
      assert_includes message, "'HeLa'"
      refute_includes message, "' HeLa'"
    end
  end

  test 'fails multi-value label pairs whose labels are in the wrong order' do
    field_values = {
      'obs/tissue_ontology_term_id' => ['FBbt:00000015 || FBbt:00000020'],
      'obs/tissue_ontology_term_id#label_pairs' => ['FBbt:00000015 || FBbt:00000020 || abdomen || thorax']
    }
    lookup = {
      'FBbt:00000015' => Struct.new(:name).new('thorax'),
      'FBbt:00000020' => Struct.new(:name).new('abdomen')
    }

    CellOntologyTerm.stub(:active_original_by_identifier, ->(identifier) { lookup[identifier] }) do
      result = Scfair::ObsLabelPairConstraintEvaluator.new(field_values: field_values, format: 'h5ad').call
      label_pair = result[:valid_checks].find { |check| check[:field] == 'obs.label_pairs.tissue_ontology_term_id' }

      assert_equal 'failed', label_pair[:status]
    end
  end

  test 'fails label pairs whose id and label hold a different number of values' do
    field_values = {
      'obs/tissue_ontology_term_id' => ['FBbt:00000015 || FBbt:00000020'],
      'obs/tissue_ontology_term_id#label_pairs' => ['FBbt:00000015 || FBbt:00000020 || thorax']
    }

    result = Scfair::ObsLabelPairConstraintEvaluator.new(field_values: field_values, format: 'h5ad').call
    label_pair = result[:valid_checks].find { |check| check[:field] == 'obs.label_pairs.tissue_ontology_term_id' }

    assert_equal 'failed', label_pair[:status]
  end

  # Maintainer decision 8: an ID not in ASAP's ontology tables leaves its label not verified (a warning); a
  # mismatch on another ID is still an error.
  test 'labels of IDs absent from the ASAP ontology tables are not verified' do
    lookup = { 'FBbt:00000015' => Struct.new(:name).new('thorax') }
    loaded = Object.new
    def loaded.exists?(identifier:) = identifier == 'FBbt:00000015'
    evaluate = lambda do |pairs|
      CellOntologyTerm.stub(:active_original_by_identifier, ->(identifier) { lookup[identifier] }) do
        CellOntologyTerm.stub(:active_original_or_successor, ->(_identifier) { nil }) do
          CellOntologyTerm.stub(:original, loaded) do
            Scfair::ObsLabelPairConstraintEvaluator.new(
              field_values: {
                'obs/tissue_ontology_term_id' => ['FBbt:00000015 || FBbt:99999999'],
                'obs/tissue_ontology_term_id#label_pairs' => [pairs]
              },
              format: 'h5ad'
            ).call
          end
        end
      end
    end

    result = evaluate.call('FBbt:00000015 || FBbt:99999999 || thorax || new structure')
    label_pair = result[:valid_checks].find { |check| check[:field] == 'obs.label_pairs.tissue_ontology_term_id' }
    assert_equal 'warning', label_pair[:status]
    assert_equal 'obs/tissue not verified for FBbt:99999999: term not in the ontology tables loaded in ASAP', label_pair[:message]
    assert_empty result[:errors]

    result = evaluate.call('FBbt:00000015 || FBbt:99999999 || abdomen || new structure')
    label_pair = result[:valid_checks].find { |check| check[:field] == 'obs.label_pairs.tissue_ontology_term_id' }
    assert_equal 'failed', label_pair[:status]
    assert_match(/ID\/label mismatch for FBbt:00000015/, label_pair[:message])
  end

  test 'label_pair_token_pairs splits ids and labels in half' do
    assert_equal [%w[A a]], Scfair::Rules.label_pair_token_pairs('A || a')
    assert_equal [%w[A a], %w[B b]], Scfair::Rules.label_pair_token_pairs('A || B || a || b')
    assert_nil Scfair::Rules.label_pair_token_pairs('A || B || a')
    assert_nil Scfair::Rules.label_pair_token_pairs('')
  end

  test 'accepts the "unknown" tissue of primary cell cultures only with the label "unknown"' do
    pair = lambda do |label|
      result = Scfair::ObsLabelPairConstraintEvaluator.new(
        field_values: {
          'obs/tissue_type' => ['primary cell culture'],
          'obs/tissue_ontology_term_id' => ['unknown'],
          'obs/tissue_ontology_term_id#label_pairs' => ["unknown || #{label}"]
        },
        format: 'h5ad'
      ).call
      result[:valid_checks].find { |check| check[:field] == 'obs.label_pairs.tissue_ontology_term_id' }[:status]
    end

    assert_equal 'passed', pair.call('unknown')
    assert_equal 'failed', pair.call('lung')
  end
end
