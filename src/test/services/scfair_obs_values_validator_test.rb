# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

# Missing values and storage types of the schema columns (release review B1, B2, B9 and the unused-categories
# part of B15), from extracts written by scfair_loom_h5ad_extract_parser.py.
class ScfairObsValuesValidatorTest < TestBaseWithoutFixtures
  def extract(columns:, var_columns: {}, index: { 'n' => 6 })
    {
      'file_inventory' => {
        'matrix' => { 'n_obs' => 6, 'n_vars' => 2 },
        'obs' => { 'column_names' => columns.keys },
        'var' => { 'column_names' => var_columns.keys }
      },
      'obs' => { 'columns' => columns, 'index' => index },
      'var' => { 'columns' => var_columns }
    }
  end

  def run_checks(doc, format: 'h5ad')
    field_values = Scfair::FieldValuesFromExtract.call(doc, format: format)
    Scfair::ObsValuesValidator.new(field_values: field_values, format: format, extract: doc).call
  end

  def complete(values, dtype: 'categorical[str]')
    { 'distinct_values' => values, 'n_missing' => 0, 'dtype' => dtype }
  end

  test 'a REQUIRED obs column with missing values fails once, with the count and example names' do
    doc = extract(columns: {
      'tissue_type' => { 'distinct_values' => %w[tissue], 'n_missing' => 2, 'missing_examples' => %w[c4 c5],
                         'dtype' => 'categorical[str]' },
      'donor_id' => complete(%w[d1])
    })
    result = run_checks(doc)
    missing = result[:errors].select { |entry| entry[:check_id] == 'obs.missing_values' }

    assert_equal ['obs/tissue_type'], missing.map { |entry| entry[:field] }
    assert_includes missing.first[:message], 'has no value on 2 of 6 observations (e.g. c4, c5)'
    assert_includes missing.first[:message], 'MUST have a value in a REQUIRED obs column'
    assert(result[:valid_checks].any? { |entry| entry[:field] == 'obs/donor_id' && entry[:status] == 'passed' })
  end

  test 'a present conditionally REQUIRED column fails on a missing value; an OPTIONAL one only warns' do
    doc = extract(columns: {
      'experimental_condition_ontology_term_id' => { 'distinct_values' => %w[na CHEBI:16412], 'n_missing' => 1,
                                                     'missing_examples' => %w[c2], 'dtype' => 'categorical[str]' },
      'strain_or_genetic_background' => { 'distinct_values' => %w[C57BL/6], 'n_missing' => 3,
                                          'missing_examples' => %w[c1 c2 c3], 'dtype' => 'str' }
    })
    result = run_checks(doc)

    error = result[:errors].find { |entry| entry[:field] == 'obs/experimental_condition_ontology_term_id' }
    assert_includes error[:message], 'conditionally REQUIRED'
    warning = result[:warnings].find { |entry| entry[:field] == 'obs/strain_or_genetic_background' }
    assert_includes warning[:message], 'OPTIONAL'
    assert(result[:errors].none? { |entry| entry[:field] == 'obs/strain_or_genetic_background' })
  end

  test 'an extract without per-column counts is not verified, never passed' do
    doc = extract(columns: { 'tissue_type' => { 'distinct_values' => %w[tissue] } })
    result = run_checks(doc)

    assert_empty result[:errors]
    codes = result[:warnings].map { |entry| [entry[:check_id], entry[:code]] }
    assert_includes codes, %w[obs.missing_values not_extracted]
    assert_includes codes, %w[h5ad.column_types not_extracted]
    assert(result[:valid_checks].none? { |entry| entry[:status] == 'passed' })
  end

  test 'multi-term values join their terms with exactly " || ", no empty term, no surrounding spaces' do
    doc = extract(columns: {
      'cell_type_ontology_term_id' => complete(['CL:0000057 || CL:0000236', 'CL:0000057||CL:0000236',
                                                'CL:0000057  || CL:0000236', 'CL:0000057 || ', ' CL:0000057']),
      'cell_type' => complete(['B cell || fibroblast', 'fibroblast']),
      'assay_ontology_term_id' => complete(['EFO:0009899 ']),
      'donor_id' => complete([' d1 '])
    })
    result = run_checks(doc)
    failed = result[:errors].select { |entry| entry[:check_id] == 'obs.value_format' }

    assert_equal %w[obs/assay_ontology_term_id obs/cell_type_ontology_term_id], failed.map { |entry| entry[:field] }.sort
    cell_type = failed.find { |entry| entry[:field] == 'obs/cell_type_ontology_term_id' }[:message]
    assert_includes cell_type, '4 distinct value(s)'
    assert_includes cell_type, 'terms not separated by exactly " || "'
    assert_includes cell_type, 'an empty term'
    assert_includes cell_type, 'leading or trailing whitespace'
    assert(result[:valid_checks].any? { |c| c[:check_id] == 'obs.value_format' && c[:field] == 'obs/cell_type' && c[:status] == 'passed' })
    # donor_id is free text: not in the checked columns.
    assert(result[:valid_checks].none? { |c| c[:check_id] == 'obs.value_format' && c[:field] == 'obs/donor_id' })
  end

  test 'value format is not verified on a truncated value list or an old extract' do
    column = complete(['CL:0000057']).merge('truncated' => true)
    result = run_checks(extract(columns: { 'cell_type_ontology_term_id' => column }))
    warning = result[:warnings].find { |entry| entry[:check_id] == 'obs.value_format' }
    assert_equal 'obs/cell_type_ontology_term_id', warning[:field]
    assert_includes warning[:message], 'not fully verified'

    old = extract(columns: { 'cell_type_ontology_term_id' => { 'distinct_values' => ['CL:0000057'] } })
    result = run_checks(old)
    assert(result[:warnings].any? { |entry| entry[:check_id] == 'obs.value_format' && entry[:message].start_with?('Not verified') })
    assert(result[:errors].none? { |entry| entry[:check_id] == 'obs.value_format' })
  end

  test 'bool columns must be numpy bool: a nullable-boolean is a type error, not a missing column' do
    doc = extract(
      columns: { 'is_primary_data' => complete(%w[True], dtype: 'nullable-boolean') },
      var_columns: { 'feature_is_filtered' => { 'per_feature_values' => %w[False False], 'dtype' => 'categorical[str]' } }
    )
    result = run_checks(doc)
    messages = result[:errors].map { |entry| entry[:message] }

    assert_includes messages, 'obs/is_primary_data MUST be bool (numpy bool), found nullable-boolean'
    assert_includes messages, 'var/feature_is_filtered MUST be bool (numpy bool), found categorical[str]'
    field_values = Scfair::FieldValuesFromExtract.call(doc, format: 'h5ad')
    presence = Scfair::ExtractPresenceValidator.new(field_values: field_values, format: 'h5ad', extract: doc).call
    refute(presence[:errors].any? { |entry| entry[:field] == 'obs/is_primary_data' })
  end

  test 'ontology and label fields must be categorical with str categories; str fields accept str or categorical' do
    doc = extract(columns: {
      'cell_type_ontology_term_id' => complete(%w[CL:0000236], dtype: 'str'),
      'cell_type' => complete(['B cell']),
      'strain_or_genetic_background' => complete(%w[C57BL/6], dtype: 'str')
    })
    result = run_checks(doc)

    assert_equal ['obs/cell_type_ontology_term_id'],
                 result[:errors].select { |entry| entry[:check_id] == 'h5ad.column_types' }.map { |entry| entry[:field] }
    assert_includes result[:errors].first[:message], 'MUST be categorical with str categories, found str'
    assert(result[:valid_checks].any? { |entry| entry[:field] == 'obs/strain_or_genetic_background' && entry[:status] == 'passed' })
  end

  test 'Loom columns are not type-checked' do
    doc = extract(columns: { 'is_primary_data' => complete(%w[True], dtype: nil) })
    result = run_checks(doc, format: 'loom')

    assert(result[:errors].none? { |entry| entry[:check_id] == 'h5ad.column_types' })
    assert(result[:warnings].none? { |entry| entry[:check_id] == 'h5ad.column_types' })
  end

  test 'unused categories are listed as a warning' do
    doc = extract(columns: {
      'cell_type_ontology_term_id' => complete(%w[CL:0000236]).merge('n_unused_categories' => 1,
                                                                    'unused_categories' => %w[CL:BAD])
    })
    warning = run_checks(doc)[:warnings].find { |entry| entry[:field] == 'obs/cell_type_ontology_term_id#categories' }

    assert_includes warning[:message], 'declares 1 categories that no observation uses (e.g. "CL:BAD")'
  end

  test 'a column stored with no value at all fails as present but empty, not as missing' do
    doc = extract(columns: { 'donor_id' => { 'distinct_values' => [], 'n_missing' => 6, 'missing_examples' => %w[c1],
                                             'dtype' => 'categorical[str]' } })
    field_values = Scfair::FieldValuesFromExtract.call(doc, format: 'h5ad')
    errors = Scfair::ExtractPresenceValidator.new(field_values: field_values, format: 'h5ad', extract: doc).call[:errors]
    donor = errors.find { |entry| entry[:field] == 'obs/donor_id' }

    assert_equal 'no_values', donor[:code]
    assert_includes donor[:message], 'is present but has no value on any of the 6 observations'
  end

  test 'an ID is validated on every observation, with or without its label' do
    doc = extract(columns: {
      'cell_type_ontology_term_id' => complete(%w[CL:0000236 CL:BAD]),
      'cell_type' => { 'distinct_values' => ['B cell'], 'n_missing' => 1, 'missing_examples' => %w[c6],
                       'dtype' => 'categorical[str]' }
    })
    doc['paired_fields'] = { 'obs' => { 'cell_type_ontology_term_id' => {
      'label_field' => 'cell_type', 'pairs' => [{ 'id' => 'CL:0000236', 'label' => 'B cell', 'n_cells' => 5 }]
    } } }
    field_values = Scfair::FieldValuesFromExtract.call(doc, format: 'h5ad')

    assert_equal %w[CL:0000236 CL:BAD], field_values['obs/cell_type_ontology_term_id']
    errors = run_checks(doc)[:errors]
    assert(errors.any? { |entry| entry[:field] == 'obs/cell_type' && entry[:check_id] == 'obs.missing_values' })
  end
end
