# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

class ScfairRulesValidationMessagesTest < TestBaseWithoutFixtures
  test 'obs label pair fields load from label_pairs in rules.yaml' do
    fields = Scfair::Rules.obs_label_pair_fields
    assert_equal 7, fields.size
    assert_equal 'assay', fields['assay_ontology_term_id']
    refute fields.key?('organism_ontology_term_id')
    assert_equal 'obs.label_pairs.assay_ontology_term_id', Scfair::Rules.obs_label_pair_check_field('assay_ontology_term_id')
  end

  test 'sex valid terms and special values load from ontology_fields in rules.yaml' do
    terms = Scfair::Rules.valid_sex_terms
    assert_equal 'female', terms['PATO:0000383']
    assert_equal %w[unknown na], Scfair::Rules.sex_special_values

    semantic = Scfair::Rules.semantic_rules_for('sex_ontology_term_id')
    assert_equal terms, semantic[:allowed_exact]
    assert_equal %w[unknown na], semantic[:allowed_special_values]
    assert_includes Scfair::Rules.semantic_field_names, 'sex_ontology_term_id'
  end

  test 'cell type banned terms load from ontology_fields in rules.yaml' do
    banned = Scfair::Rules.banned_cell_type_terms
    # schema.md excludes only CL:0000255 and CL:0000257 (CL:0000548 animal cell was dropped).
    assert_equal %w[CL:0000255 CL:0000257], banned

    semantic = Scfair::Rules.semantic_rules_for('cell_type_ontology_term_id')
    assert_equal banned, semantic[:forbidden_exact]
  end

  test 'anndata index translations load from rules.yaml' do
    var = Scfair::Rules.var_index_config
    assert_equal 'var.index', var[:schema]
    assert_equal 'var/_index', var[:h5ad][:path]
    assert_equal %w[_index index], var[:h5ad][:storage_keys]
    assert_equal '/row_attrs/Accession', var[:loom][:path]
    assert_equal 'var_index_key', var[:loom][:manifest_key]
    assert_equal %w[Accession index _index], var[:loom][:storage_keys]

    obs = Scfair::Rules.anndata_index(:obs)
    assert_equal 'obs.index', obs[:schema]
    assert_equal 'obs/_index', obs[:h5ad][:path]
  end

  test 'cross-field cell line checks load from rules.yaml' do
    checks = Scfair::Rules.cross_field_cell_line_checks
    assert_equal %w[CF-2a CF-2b CF-2c CF-2d CF-2f], checks.map { |entry| entry[:key] }.sort
    ethnicity = checks.find { |entry| entry[:id] == 'CF-2a-cell-line-ethnicity' }
    assert_equal 'self_reported_ethnicity_ontology_term_id', ethnicity[:token]
    assert_includes ethnicity[:fail], 'must be "na"'
  end

  test 'cross-field violation messages use yaml templates' do
    violation = Scfair::Rules.cross_field_violation_message(
      'CF-1',
      format: 'h5ad',
      assay: 'EFO:0009899',
      allowed: 'cell, nucleus',
      value: 'na'
    )

    assert_equal 'obs/suspension_type', violation[:field]
    assert_equal 'CF-1', violation[:rule_key]
    assert_includes violation[:message], 'EFO:0009899'
    assert_includes violation[:message], 'cell, nucleus'
  end

  test 'CF-4 organoid embryo term loads from rule mapping' do
    assert_equal 'UBERON:0000922', Scfair::Rules.cross_field_organoid_embryo_term

    violation = Scfair::Rules.cross_field_violation_message(
      'CF-4',
      format: 'h5ad',
      forbidden_term: 'UBERON:0000922',
      value: 'UBERON:0000922'
    )

    assert_equal 'obs/tissue_ontology_term_id', violation[:field]
    assert_includes violation[:message], 'UBERON:0000922'
    assert_includes violation[:message], 'embryo'
    assert_equal :error, violation[:severity]
  end

  test 'organism-specific skip messages load from rules.yaml' do
    message = Scfair::Rules.organism_specific_skip_message('sex', :not_celegans)
    assert_includes message, 'C. elegans'
  end

  test 'file organism display metadata loads from rules.yaml' do
    assert_equal 'File organism', Scfair::Rules.organism_specific_file_organism_label
    assert_includes Scfair::Rules.organism_specific_file_organism_source, 'organism_ontology_term_id'
  end

  test 'ontology semantics organism-specific constraints load by check name' do
    entries = Scfair::Rules.ontology_semantics_organism_specific_entries(
      'self_reported_ethnicity_ontology_term_id',
      'special_values',
      variant: :human
    )
    assert_equal 3, entries.size
    assert_equal '"na" is forbidden for Homo sapiens', entries.last[:value].to_s
    assert_equal '_default', Scfair::Rules.ontology_semantics_organism_specific_check_key(
      'self_reported_ethnicity_ontology_term_id',
      'descendants'
    )
  end

  test 'semantic rules are strict by default and list the O7 branches' do
    %w[assay_ontology_term_id cell_type_ontology_term_id development_stage_ontology_term_id
       tissue_ontology_term_id disease_ontology_term_id self_reported_ethnicity_ontology_term_id].each do |field|
      assert_equal false, Scfair::Rules.semantic_rules_for(field)[:include_roots], field
    end

    tissue = Scfair::Rules.semantic_rules_for('tissue_ontology_term_id')
    assert_includes tissue[:forbidden_branches], 'UBERON:0003100'
    assert_includes tissue[:forbidden_branches], 'UBERON:0003101'
    assert_includes tissue[:forbidden_branches], 'UBERON:0007197'
    assert_includes Scfair::Rules.semantic_rules_for('disease_ontology_term_id')[:allowed_exact], 'MONDO:0021178'
  end

  test 'ontology lineage context loads from rules.yaml' do
    assert_equal 'UBERON', Scfair::Rules.ontology_lineage_merged_product_tag
    prefixes = Scfair::Rules.ontology_lineage_merged_prefixes
    %w[UBERON CL FBbt HsapDv RnorDv].each { |prefix| assert_includes prefixes, prefix }
    %w[ZFS HAO EFO MONDO].each { |prefix| refute_includes prefixes, prefix }
  end

  test 'obs layer field checks load from rules.yaml with format paths' do
    checks = Scfair::Rules.layer_field_checks(:obs, 'assay_ontology_term_id', format: 'h5ad')
    assert_operator checks.size, :>=, 1
    first_text = checks.first.is_a?(Hash) ? checks.first[:text] : checks.first
    assert_includes first_text, 'obs/assay_ontology_term_id'

    loom_checks = Scfair::Rules.layer_field_checks(:obs, 'tissue_type', format: 'loom')
    first_loom = loom_checks.first.is_a?(Hash) ? loom_checks.first[:text] : loom_checks.first
    last_loom = loom_checks.last.is_a?(Hash) ? loom_checks.last[:text] : loom_checks.last
    assert_includes first_loom, '/col_attrs/tissue_type'
    assert_includes last_loom, 'tissue, organoid, cell line, primary cell culture'
  end

  test 'presence check ids classify required field messages' do
    assert Scfair::Rules.presence_check_id?('obs.required_presence')
    assert Scfair::Rules.presence_check_id?('uns.required_presence')
    assert Scfair::Rules.presence_check_id?('var.required')
    assert Scfair::Rules.ontology_format_check_id?('ontology.format')

    assert_equal 'obs.required_presence', Scfair::Rules.presence_check_id_for_field('obs/assay')
    assert_equal 'uns.required_presence', Scfair::Rules.presence_check_id_for_field('uns/title')
    assert_equal 'var.required', Scfair::Rules.presence_check_id_for_field('var/feature_name')

    assert_equal 'Found obs/assay metadata',
                 Scfair::Rules.check_message('obs.required_presence', 'found', format: 'h5ad', path: 'obs/assay')
    assert_equal 'Found /col_attrs/assay metadata',
                 Scfair::Rules.check_message('obs.required_presence', 'found', format: 'loom', path: '/col_attrs/assay')
    assert_equal 'Missing uns/title metadata (required by schema)',
                 Scfair::Rules.check_message('uns.required_presence', 'missing', format: 'h5ad', path: 'uns/title')
  end

  test 'required_field_yaml_path and field_declarative_yaml_paths return correct paths' do
    assert_equal 'required.obs.0', Scfair::Rules.required_field_yaml_path(:obs, 'assay_ontology_term_id')
    assert_equal 'required.uns.0', Scfair::Rules.required_field_yaml_path(:uns, 'title')
    assert_equal 'required.var.0', Scfair::Rules.required_field_yaml_path(:var, 'feature_is_filtered')
    assert_nil Scfair::Rules.required_field_yaml_path(:obs, 'nonexistent_field')

    paths = Scfair::Rules.field_declarative_yaml_paths(:obs, 'sex_ontology_term_id')
    assert paths.any? { |p| p[:path].start_with?('required.obs.') }
    assert paths.any? { |p| p[:path].start_with?('label_pairs.') }
    assert paths.any? { |p| p[:path].start_with?('ontology_fields.') }
  end
end
