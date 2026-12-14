# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

class ScfairUnsOptionalKeysValidatorTest < TestBaseWithoutFixtures
  def validate(uns, obs_columns: %w[cell_type donor_id], counts: {}, obsm: [], format: 'h5ad')
    values = {
      Scfair::Rules.metadata_column_list_key('uns') => uns.keys,
      Scfair::Rules.metadata_column_list_key('obs') => obs_columns
    }
    uns.each do |key, entry|
      values["uns/#{key}"] = Array(entry[:values])
      values["uns/#{key}#size"] = [entry.fetch(:size, Array(entry[:values]).size).to_s]
      values["uns/#{key}#kind"] = [entry.fetch(:kind, 'array')]
      values["uns/#{key}#utf8"] = [entry[:utf8].to_s] if entry.key?(:utf8)
    end
    values[Scfair::FieldValuesFromExtract::OBS_CATEGORY_COUNTS_KEY] = counts if counts.any?
    obsm.each { |key| values["obsm/#{key}"] = ['__array__'] }
    Scfair::UnsOptionalKeysValidator.new(field_values: values, format: format).call
  end

  def check(result, name)
    result[:valid_checks].find { |c| c[:field] == "uns.optional.#{name}" }
  end

  test 'reports empty uns values' do
    result = validate({ 'title' => { values: ['T'] }, 'citation' => { values: [], size: 0, kind: 'scalar' } })

    assert_equal 'failed', check(result, 'non_empty')[:status]
    assert_match(/citation/, check(result, 'non_empty')[:message])
  end

  test 'batch_condition must name obs columns' do
    assert_equal 'passed', check(validate({ 'batch_condition' => { values: %w[donor_id] } }), 'batch_condition')[:status]

    bad = validate({ 'batch_condition' => { values: %w[donor_id patient] } })
    assert_match(/not found in obs: patient/, check(bad, 'batch_condition')[:message])
  end

  test 'colors need one color per category, a single model and a categorical column' do
    counts = { 'cell_type' => { 'n_categories' => 3, 'categorical' => true }, 'donor_id' => { 'n_categories' => 2, 'categorical' => false } }

    ok = validate({ 'cell_type_colors' => { values: %w[#ff0000 #00FF00 #0000ff] } }, counts: counts)
    assert_equal 'passed', check(ok, 'colors')[:status], ok[:errors].inspect

    named = validate({ 'cell_type_colors' => { values: %w[aqua BlueViolet red] } }, counts: counts)
    assert_equal 'passed', check(named, 'colors')[:status], named[:errors].inspect

    bad = validate({
      'cell_type_colors' => { values: %w[#ff0000 red] },
      'donor_id_colors' => { values: %w[notacolor #00ff00] },
      'missing_colors' => { values: %w[red] }
    }, counts: counts)
    message = check(bad, 'colors')[:message]
    assert_includes message, 'cell_type_colors: 2 colors for 3 categories'
    assert_includes message, 'cell_type_colors: all colors MUST use the same color model'
    assert_includes message, 'donor_id_colors: donor_id MUST be a categorical obs column'
    assert_includes message, 'donor_id_colors: not a CSS4 color name or #rrggbb hex color: notacolor'
    assert_includes message, 'missing_colors: missing is not an obs column'
  end

  test 'default_embedding must be an obsm key' do
    assert_equal 'passed', check(validate({ 'default_embedding' => { values: ['X_umap'] } }, obsm: %w[X_umap]), 'default_embedding')[:status]

    bad = validate({ 'default_embedding' => { values: ['X_tsne'] } }, obsm: %w[X_umap])
    assert_match(/MUST match an obsm key \(available: X_umap\)/, check(bad, 'default_embedding')[:message])
  end

  test 'X_approximate_distribution and citation values' do
    result = validate({
      'X_approximate_distribution' => { values: ['poisson'] },
      'citation' => { values: ['see paper'] }
    })

    assert_equal 'failed', check(result, 'X_approximate_distribution')[:status]
    assert_equal 'failed', check(result, 'citation')[:status]
    assert_empty result[:warnings]

    ok = validate({
      'X_approximate_distribution' => { values: ['count'] },
      'citation' => { values: ['https://doi.org/10.1038/s41586-020-2157-4'] }
    })
    %w[X_approximate_distribution citation].each { |name| assert_equal 'passed', check(ok, name)[:status], name }
  end

  # schema.md citation: "This MUST be the DOI URL of the publication"; a value containing a URL is only a warning.
  test 'citation must be the DOI URL itself; text containing a URL is a warning' do
    cellxgene = validate({ 'citation' => { values: ['Publication: https://doi.org/10.1002/path.70067 Dataset Version: https://example.org/x.h5ad'] } })
    assert_equal 'warning', check(cellxgene, 'citation')[:status]
    assert_empty cellxgene[:errors]
    assert_match(/MUST be the DOI URL of the publication/, cellxgene[:warnings].first[:message])

    assert_equal 'warning', check(validate({ 'citation' => { values: ['see https://example.org/paper'] } }), 'citation')[:status]

    assert_equal 'failed', check(validate({ 'citation' => { values: ['10.1038/s41586-020-2157-4'] } }), 'citation')[:status]
    assert_equal 'passed', check(validate({ 'citation' => { values: ['http://dx.doi.org/10.1002/path.70067'] } }), 'citation')[:status]
  end

  # The content is validated under extension.analysis_json (SchemaExtensionValidator).
  test 'analysis_pipeline content is left to extension.analysis_json' do
    present = validate({ 'analysis_pipeline' => { values: ['{not json'] } })
    assert_equal 'skipped', check(present, 'analysis_pipeline')[:status]
    assert_match(/under extension\.analysis_json/, check(present, 'analysis_pipeline')[:message])
    assert_empty present[:errors]

    absent = validate({ 'title' => { values: ['T'] } })
    assert_equal 'analysis_pipeline not present', check(absent, 'analysis_pipeline')[:message]
  end

  # schema_analysis_json.md: "valid JSON, encoded in UTF-8 without BOM". The extractor replaces invalid bytes when it
  # decodes, so the extract records whether the stored bytes are strict UTF-8 ("<path>#utf8").
  test 'analysis_pipeline fails when its stored bytes are not UTF-8' do
    # What the extractor gives for the bytes {"a": "caf\xe9"}: the decoded value carries U+FFFD.
    invalid = validate({ 'analysis_pipeline' => { values: ["{\"a\": \"caf\uFFFD\"}"], kind: 'scalar', utf8: false } })
    assert_equal 'failed', check(invalid, 'analysis_pipeline')[:status]
    assert_equal ['analysis_pipeline MUST be a UTF-8 string (schema_analysis_json.md): its stored bytes are not valid UTF-8'],
                 invalid[:errors].map { |error| error[:message] }
    assert_equal ['uns.optional.analysis_pipeline'], invalid[:errors].map { |error| error[:field] }

    valid = validate({ 'analysis_pipeline' => { values: ['{"a": "café"}'], kind: 'scalar', utf8: true } })
    assert_equal 'passed', check(valid, 'analysis_pipeline')[:status]
    assert_match(/under extension\.analysis_json/, check(valid, 'analysis_pipeline')[:message])
    assert_empty valid[:errors]

    loom_values = { Scfair::Rules.metadata_column_list_key('uns') => ['analysis_pipeline'],
                    '/attrs/analysis_pipeline' => ['{}'], '/attrs/analysis_pipeline#utf8' => ['false'] }
    loom = Scfair::UnsOptionalKeysValidator.new(field_values: loom_values, format: 'loom').call
    assert_equal 'failed', check(loom, 'analysis_pipeline')[:status]
  end

  test 'the extract UTF-8 flag of analysis_pipeline reaches the check' do
    extract = {
      'file_inventory' => {
        'uns' => {
          'top_level_keys' => %w[analysis_pipeline title],
          'entries' => {
            'analysis_pipeline' => { 'kind' => 'scalar', 'size' => 1, 'utf8' => false },
            'title' => { 'kind' => 'scalar', 'size' => 1, 'utf8' => true }
          }
        }
      },
      'uns' => { 'analysis_pipeline' => { 'type' => 'string', 'value' => "{\"a\": \"caf\uFFFD\"}" },
                 'title' => { 'type' => 'string', 'value' => 'T' } }
    }
    values = Scfair::FieldValuesFromExtract.call(extract, format: 'h5ad')
    assert_equal ['false'], values['uns/analysis_pipeline#utf8']
    assert_equal ['true'], values['uns/title#utf8']

    result = Scfair::UnsOptionalKeysValidator.new(field_values: values, format: 'h5ad').call
    assert_equal 'failed', check(result, 'analysis_pipeline')[:status]
  end
end
