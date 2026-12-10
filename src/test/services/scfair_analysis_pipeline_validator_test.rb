# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

# uns/analysis_pipeline against schema_analysis_json.md. The fixture is the schema's Appendix A example
# ("a complete, valid analysis_json document").
class ScfairAnalysisPipelineValidatorTest < TestBaseWithoutFixtures
  EXAMPLE = Rails.root.join('test/fixtures/files/scfair/analysis_pipeline_example.json').freeze

  def example
    JSON.parse(File.read(EXAMPLE))
  end

  def validate(document)
    raw = document.is_a?(String) ? document : JSON.generate(document)
    Scfair::AnalysisPipelineValidator.new(raw).call
  end

  test 'the schema Appendix A example passes without errors or warnings' do
    result = validate(File.read(EXAMPLE))

    assert_empty result[:errors]
    assert_empty result[:warnings]
  end

  test 'rejects invalid JSON, a BOM and a value that is not an object' do
    assert_match(/MUST be valid JSON/, validate('{not json')[:errors].join)
    assert_match(/without BOM/, validate("﻿#{File.read(EXAMPLE)}")[:errors].join)
    assert_match(/MUST be a JSON object \(found array\)/, validate('[]')[:errors].join)
  end

  test 'requires the top-level fields and a published schema_version' do
    doc = example
    doc.delete('pipeline_name')
    doc.delete('pipeline_version')
    doc['schema_version'] = '7.1.0'

    errors = validate(doc)[:errors]

    assert_includes errors, 'analysis_pipeline is missing required field pipeline_name'
    assert_includes errors, 'analysis_pipeline is missing required field pipeline_version'
    assert errors.any? { |m| m.include?('schema_version "7.1.0" MUST match the core schema version') }, errors.inspect
  end

  test 'pipeline_version may be null and steps may be empty' do
    doc = example
    doc['pipeline_version'] = nil
    doc['steps'] = []

    assert_empty validate(doc)[:errors]
  end

  test 'checks per-step required fields, types and step_category' do
    doc = example
    doc['steps'][0].delete('command')
    doc['steps'][1]['step_category'] = 'Normalisation'
    doc['steps'][2]['random_seed'] = '42'
    doc['steps'][3]['resources']['cpu'] = 2.5
    doc['steps'] << 'not a step'

    errors = validate(doc)[:errors]

    assert_includes errors, 'steps[0] is missing required field command'
    assert_includes errors, 'steps[1].step_category "Normalisation" is not an allowed category (or "Other")'
    assert_includes errors, 'steps[2].random_seed MUST be integer or null (found string)'
    assert_includes errors, 'steps[3].resources.cpu MUST be integer or null (found number)'
    assert_includes errors, 'steps[8] MUST be an object (found string)'
  end

  test 'accepts every step category of the schema, Neighborhood Graph and Cell Segmentation included' do
    categories = Scfair::Rules.analysis_json_rules[:step_categories]

    assert_equal 47, categories.size
    assert_includes categories, 'Neighborhood Graph'
    assert_includes categories, 'Cell Segmentation'
    assert_includes categories, 'Other'
  end

  test 'checks enumerations, URLs, dates and reserved custom keys' do
    doc = example
    step = doc['steps'][0]
    step['docker_repo'] = 'dockerhub.io'
    step['conda_env_url'] = 'not a url'
    step['execution_timestamp'] = '2024-01-15 10:35'
    step['inputs'][0]['type'] = 'directory'
    step['__internal'] = true
    doc['creation_date'] = '16/01/2024'

    errors = validate(doc)[:errors]

    assert_includes errors, 'steps[0].docker_repo MUST be one of dockerhub, ghcr, quay, custom (found "dockerhub.io")'
    assert_includes errors, 'steps[0].conda_env_url MUST be a valid URL (found "not a url")'
    assert errors.any? { |m| m.start_with?('steps[0].execution_timestamp MUST be an ISO 8601 date-time') }, errors.inspect
    assert errors.any? { |m| m.start_with?('analysis_pipeline.creation_date MUST be an ISO 8601 date-time') }, errors.inspect
    assert_includes errors, 'steps[0].inputs[0].type MUST be one of file, metadata_key, url (found "directory")'
    assert_includes errors, 'steps[0] custom field names MUST NOT start with "__": __internal'
  end

  test 'steps must be in chronological order of execution_timestamp' do
    doc = example
    doc['steps'][2]['execution_timestamp'] = '2024-01-15T09:00:00Z'

    errors = validate(doc)[:errors]

    assert errors.any? { |m| m.start_with?('steps MUST be in chronological order: steps[2] ("Normalization")') }, errors.inspect
  end

  test 'SHOULD rules are warnings: environment for reproducible steps and unique step labels' do
    doc = example
    %w[docker_repo docker_image_url docker_image_name docker_image_digest].each { |key| doc['steps'][1][key] = nil }
    doc['steps'][2]['step_label'] = doc['steps'][1]['step_label']

    result = validate(doc)

    assert_empty result[:errors]
    assert result[:warnings].any? { |m| m.start_with?('A Docker image or conda environment SHOULD be provided') && m.include?('steps[1]') }, result[:warnings].inspect
    assert result[:warnings].any? { |m| m.start_with?('step_label SHOULD be unique') }, result[:warnings].inspect

    doc['steps'][1]['conda_env_file'] = "name: qc\ndependencies:\n  - scanpy=1.10.1\n"
    refute validate(doc)[:warnings].any? { |m| m.start_with?('A Docker image') }
  end

  # Maintainer decision (2026-12-10): every SHOULD / RECOMMENDED rule a program can check is a warning.
  test 'pipeline_version SHOULD follow Semantic Versioning when it is not null' do
    %w[5.0.0 1.3.2 1.0.0-rc.1+build.5].each do |version|
      doc = example
      doc['pipeline_version'] = version
      assert_empty validate(doc)[:warnings], version
    end

    %w[v5 5 5.0 v5.0.0 05.0.0].each do |version|
      doc = example
      doc['pipeline_version'] = version
      result = validate(doc)
      assert_empty result[:errors], version
      assert result[:warnings].any? { |m| m.start_with?('analysis_pipeline pipeline_version SHOULD follow Semantic Versioning') && m.include?(version.inspect) }, version
    end
  end

  test 'parameter types SHOULD come from the schema vocabulary and are RECOMMENDED' do
    doc = example
    doc['steps'][0]['parameters'][0]['type'] = 'int'
    doc['steps'][1]['parameters'][0].delete('type')
    doc['steps'][1]['parameters'][1]['type'] = nil

    warnings = validate(doc)[:warnings]

    assert_includes warnings, 'parameter type SHOULD be one of "string", "integer", "float", "boolean", "array": other values in steps[0].parameters[0] ("int")'
    assert_includes warnings, 'parameter type is RECOMMENDED: missing in steps[1].parameters[0], steps[1].parameters[1]'
  end

  test 'RECOMMENDED and conditionally RECOMMENDED step fields are warnings' do
    doc = example
    doc['steps'][0].delete('software_version')
    doc['steps'][1]['docker_repo'] = nil
    doc['steps'][2]['docker_image_url'] = nil
    doc['steps'][2]['docker_image_name'] = nil
    doc['steps'][3]['docker_image_digest'] = nil
    doc['steps'][4].delete('parameters')
    doc['steps'][4]['inputs'] = nil
    doc['steps'][5].delete('outputs')
    doc['steps'][0]['inputs'][0]['format'] = nil
    doc['steps'][6]['outputs'][0]['location'] = nil

    result = validate(doc)

    assert_empty result[:errors]
    warnings = result[:warnings]
    assert_includes warnings, 'software_version is RECOMMENDED (null if not applicable or unknown): missing in steps[0]'
    assert_includes warnings, 'docker_repo is RECOMMENDED when command is not null and a Docker image was used: missing in steps[1]'
    assert_includes warnings, 'docker_image_url is RECOMMENDED when docker_repo is not null: missing in steps[2]'
    assert_includes warnings, 'docker_image_name is RECOMMENDED when docker_repo is not null: missing in steps[2]'
    assert_includes warnings, 'docker_image_digest is RECOMMENDED when docker_image_name is not null: missing in steps[3]'
    assert_includes warnings, 'parameters is RECOMMENDED when command is not null (null if not applicable): missing in steps[4]'
    assert_includes warnings, 'inputs is RECOMMENDED when command is not null: missing in steps[4]'
    assert_includes warnings, 'outputs is RECOMMENDED when command is not null: missing in steps[5]'
    assert_includes warnings, 'input/output format is RECOMMENDED when type is "file": missing in steps[0].inputs[0]'
    assert_includes warnings, 'input/output location is RECOMMENDED: missing in steps[6].outputs[0]'
  end

  test 'null values that the schema allows meet the recommendation' do
    doc = example
    doc['steps'][0]['software_version'] = nil
    doc['steps'][0]['parameters'] = nil
    doc['steps'][0]['inputs'] = []
    doc['steps'][0]['inputs'] << { 'label' => 'PCA', 'type' => 'metadata_key', 'format' => nil, 'location' => "obsm['X_pca']" }

    assert_empty validate(doc)[:warnings]
  end

  # Maintainer decision 12: a metadata_key location SHOULD be a Python-style accessor string.
  test 'metadata_key locations SHOULD be Python-style accessors' do
    accessors = ["obsm['X_pca']", 'X', 'raw.X', "layers['counts']", "obs['leiden']", "uns['neighbors']['params']", 'obs_names',
                 %q{var["gene name"]}, "adata.obsm['X_umap']", "mod['rna'].obsm['X_umap']", "mod['atac'].raw.X"]
    doc = example
    doc['steps'][0]['inputs'] = accessors.map { |location| { 'label' => location, 'type' => 'metadata_key', 'format' => nil, 'location' => location } }
    assert_empty validate(doc)[:warnings]

    doc['steps'][0]['inputs'] = ['/col_attrs/_umap_4_umap_2D', 'obsm.X_pca', "obsm['X_pca'", 'neighbors'].map do |location|
      { 'label' => 'x', 'type' => 'metadata_key', 'format' => nil, 'location' => location }
    end
    doc['steps'][0]['inputs'] << { 'label' => 'file', 'type' => 'file', 'format' => 'loom', 'location' => '/data/out.loom' }
    assert_equal [%q{metadata_key location SHOULD be a Python-style accessor string such as "obsm['X_pca']": other values in } +
                  %q{steps[0].inputs[0] ("/col_attrs/_umap_4_umap_2D"), steps[0].inputs[1] ("obsm.X_pca"), steps[0].inputs[2] ("obsm['X_pca'") and 1 more}],
                 validate(doc)[:warnings]
  end

  test 'a RECOMMENDED-field warning lists three paths and counts the rest' do
    doc = example
    doc['steps'].each { |step| step.delete('software_version') }

    assert_includes validate(doc)[:warnings],
                    'software_version is RECOMMENDED (null if not applicable or unknown): missing in steps[0], steps[1], steps[2] and 5 more'
  end

  test 'a non-reproducible step (command null) needs no environment' do
    doc = example
    last = doc['steps'].last

    assert_nil last['command']
    assert_nil last['docker_image_name']
    assert_empty validate(doc)[:warnings]
  end
end
