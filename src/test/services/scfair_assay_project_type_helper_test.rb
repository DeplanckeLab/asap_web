# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

class ScfairAssayProjectTypeHelperTest < TestBaseWithoutFixtures
  test 'visium assay term maps to spat' do
    field_values = { 'obs/assay_ontology_term_id' => ['EFO:0022857'] }

    assert_equal 'spat', Scfair::AssayProjectTypeHelper.tag_for(field_values: field_values, format: 'h5ad')
  end

  test 'slide-seq assay term maps to spat' do
    field_values = { '/col_attrs/assay_ontology_term_id' => ['EFO:0030062'] }

    assert_equal 'spat', Scfair::AssayProjectTypeHelper.tag_for(field_values: field_values, format: 'loom')
  end

  test 'visium assay label maps to spat when ontology id is absent' do
    field_values = { 'obs/assay' => ['Visium Spatial Gene Expression V1'] }

    assert_equal 'spat', Scfair::AssayProjectTypeHelper.tag_for(field_values: field_values, format: 'h5ad')
  end

  test '10x multiome assay maps to multi before atac' do
    field_values = { 'obs/assay_ontology_term_id' => ['EFO:0030059'] }

    assert_equal 'multi', Scfair::AssayProjectTypeHelper.tag_for(field_values: field_values, format: 'h5ad')
  end

  test 'scATAC-seq root assay maps to atac' do
    field_values = { 'obs/assay_ontology_term_id' => ['EFO:0010891'] }

    assert_equal 'atac', Scfair::AssayProjectTypeHelper.tag_for(field_values: field_values, format: 'h5ad')
  end

  test 'ATAC descendant maps to atac via ontology lineage' do
    resolver = Object.new
    def resolver.descendant_of?(term, root)
      term == 'EFO:NEW_ATAC' && root == 'EFO:0920117'
    end
    field_values = { 'obs/assay_ontology_term_id' => ['EFO:NEW_ATAC'] }

    assert_equal 'atac', Scfair::AssayProjectTypeHelper.tag_for(
      field_values: field_values,
      format: 'h5ad',
      resolver: resolver
    )
  end

  test 'ATAC assay label maps to atac when ontology id is absent' do
    field_values = { '/col_attrs/assay' => ['scATAC-seq'] }

    assert_equal 'atac', Scfair::AssayProjectTypeHelper.tag_for(field_values: field_values, format: 'loom')
  end

  test 'spatial assay wins over multiome when both are present' do
    field_values = {
      'obs/assay_ontology_term_id' => ['EFO:0022857', 'EFO:0030059']
    }

    assert_equal 'spat', Scfair::AssayProjectTypeHelper.tag_for(field_values: field_values, format: 'h5ad')
  end

  test 'standard scRNA-seq assay does not map to spat atac or multi' do
    field_values = { 'obs/assay_ontology_term_id' => ['EFO:0009899'] }

    assert_nil Scfair::AssayProjectTypeHelper.tag_for(field_values: field_values, format: 'h5ad')
  end

  test 'catalog visium assay maps to spat' do
    assays = [{ 'ontology_term_id' => 'EFO:0022857', 'label' => 'Visium Spatial Gene Expression V1' }]

    assert_equal 'spat', Scfair::AssayProjectTypeHelper.tag_for_catalog_assays(assays)
  end

  test 'catalog scRNA-seq assay does not map to spat' do
    assays = [{ ontology_term_id: 'EFO:0009899', label: "10x 3' v3" }]

    assert_nil Scfair::AssayProjectTypeHelper.tag_for_catalog_assays(assays)
  end

  test 'catalog assays are atac or multiome only when every term is ATAC-like' do
    assert Scfair::AssayProjectTypeHelper.catalog_assays_atac_or_multiome_only?(
      [{ ontology_term_id: 'EFO:0030059', label: '10x multiome' }]
    )
    assert Scfair::AssayProjectTypeHelper.catalog_assays_atac_or_multiome_only?(
      [{ ontology_term_id: 'EFO:0010891', label: 'scATAC-seq' }]
    )
    refute Scfair::AssayProjectTypeHelper.catalog_assays_atac_or_multiome_only?(
      [
        { ontology_term_id: 'EFO:0030059', label: '10x multiome' },
        { ontology_term_id: 'EFO:0009899', label: "10x 3' v3" }
      ]
    )
    refute Scfair::AssayProjectTypeHelper.catalog_assays_atac_or_multiome_only?(
      [{ ontology_term_id: 'EFO:0009899', label: "10x 3' v3" }]
    )
    refute Scfair::AssayProjectTypeHelper.catalog_assays_atac_or_multiome_only?([])
  end

  test 'splits ATAC assays into paired, unpaired and other assays' do
    classes = Scfair::AssayProjectTypeHelper.atac_assay_classes(
      %w[EFO:0030059 EFO:0022962 EFO:0010891 EFO:0030007 EFO:0009899]
    )

    assert_equal %w[EFO:0030059 EFO:0022962], classes[:paired]
    assert_equal %w[EFO:0010891 EFO:0030007], classes[:unpaired]
    assert_equal %w[EFO:0009899], classes[:other]
  end

  test 'a scATAC-seq descendant is paired when it also descends from single-cell RNA sequencing' do
    resolver = Object.new
    def resolver.descendant_of?(term, root)
      { 'EFO:NEW_PAIRED' => %w[EFO:0920117 EFO:0008913], 'EFO:NEW_ATAC' => %w[EFO:0920117] }.fetch(term, []).include?(root)
    end

    classes = Scfair::AssayProjectTypeHelper.atac_assay_classes(%w[EFO:NEW_PAIRED EFO:NEW_ATAC], resolver: resolver)

    assert_equal %w[EFO:NEW_PAIRED], classes[:paired]
    assert_equal %w[EFO:NEW_ATAC], classes[:unpaired]
  end

  # schema_atac.md (c92e823): the scope root is EFO:0920117 sc/snATAC-seq, so sciATAC-seq EFO:0920119, which EFO
  # places outside scATAC-seq EFO:0010891, is an unpaired ATAC assay; so is the root itself.
  test 'sc/snATAC-seq and sciATAC-seq are unpaired ATAC assays, without the ontology lineage' do
    resolver = Object.new
    def resolver.descendant_of?(_term, _root)
      false
    end

    classes = Scfair::AssayProjectTypeHelper.atac_assay_classes(%w[EFO:0920117 EFO:0920119 EFO:0009899], resolver: resolver)

    assert_equal %w[EFO:0920117 EFO:0920119], classes[:unpaired]
    assert_equal %w[EFO:0009899], classes[:other]
    assert_equal 'atac', Scfair::AssayProjectTypeHelper.tag_for(
      field_values: { 'obs/assay_ontology_term_id' => ['EFO:0920119'] }, format: 'h5ad', resolver: resolver
    )
    assert Scfair::AssayProjectTypeHelper.atac_feature_var?({ 'obs/assay_ontology_term_id' => %w[EFO:0920119] }, 'h5ad',
                                                            resolver: resolver)
  end

  test 'the ATAC scope root comes from rules.yaml' do
    assert_equal 'EFO:0920117', Scfair::Rules.atac_extension_rules[:assay_root]
    assert_equal 'EFO:0920117', Scfair::AssayProjectTypeHelper.atac_assay_root
  end

  test 'the var holds ATAC features only when every assay is an unpaired scATAC-seq assay' do
    atac_var = lambda do |terms|
      Scfair::AssayProjectTypeHelper.atac_feature_var?({ 'obs/assay_ontology_term_id' => terms }, 'h5ad')
    end

    assert atac_var.call(%w[EFO:0010891 EFO:0030007])
    refute atac_var.call(%w[EFO:0030059])
    refute atac_var.call(%w[EFO:0010891 EFO:0009899])
    refute atac_var.call(%w[EFO:0009899])
    assert_equal %w[feature_is_filtered feature_biotype feature_chromosome],
                 Scfair::AssayProjectTypeHelper.required_var_fields({ 'obs/assay_ontology_term_id' => %w[EFO:0010891] }, 'h5ad')
    assert_equal Scfair::Rules.required_var_fields,
                 Scfair::AssayProjectTypeHelper.required_var_fields({ 'obs/assay_ontology_term_id' => %w[EFO:0030059] }, 'h5ad')
  end
end
