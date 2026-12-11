# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

# schema_multiome.md: a paired RNA + ATAC dataset stored as .h5mu (M1-M3).
class ScfairMultiomeStructureValidatorTest < TestBaseWithoutFixtures
  # EFO is_a ancestors used here: 10x multiome is paired (sc/snATAC-seq and scRNA-seq), 10x scATAC-seq unpaired.
  LINEAGE = {
    'EFO:0030059' => %w[EFO:0010891 EFO:0920117 EFO:0008913],
    'EFO:0030007' => %w[EFO:0010891 EFO:0920117]
  }.freeze

  def resolver
    lineage = LINEAGE
    stub = Object.new
    stub.define_singleton_method(:descendant_of?) { |term, root| term == root || Array(lineage[term]).include?(root) }
    stub
  end

  def atac_modality(overrides = {})
    {
      'encoding_type' => 'anndata', 'n_obs' => 3, 'obs_index_matches' => true, 'obs_column_names' => ['tss_enrichment'],
      'uns_keys' => [], 'uns' => {}, 'obsm' => {},
      'matrix' => { 'n_obs' => 3, 'n_vars' => 2, 'encoding' => 'csr_matrix' },
      'var' => {
        'column_names' => %w[feature_is_filtered feature_biotype feature_chromosome],
        'columns' => {
          'feature_is_filtered' => { 'per_feature_values' => %w[False False] },
          'feature_biotype' => { 'per_feature_values' => %w[peak peak] },
          'feature_chromosome' => { 'per_feature_values' => %w[1 1] }
        },
        'index' => { 'per_feature_values' => %w[1:100-200 1:300-450] }
      },
      'raw' => { 'present' => false }
    }.merge(overrides)
  end

  def rna_modality(overrides = {})
    {
      'encoding_type' => 'anndata', 'n_obs' => 3, 'obs_index_matches' => true, 'obs_column_names' => ['n_genes'],
      'uns_keys' => ['X_approximate_distribution'], 'uns' => { 'X_approximate_distribution' => { 'type' => 'string', 'value' => 'count' } },
      'obsm' => { 'X_umap' => { 'shape' => [3, 2], 'dtype' => 'float32', 'has_inf' => false, 'has_nan' => false } },
      'matrix' => { 'n_obs' => 3, 'n_vars' => 4, 'encoding' => 'csr_matrix' }
    }.merge(overrides)
  end

  def extract(modality: nil, modalities: %w[atac rna], uns_keys: %w[title], root: 'MuData')
    modality ||= { 'atac' => atac_modality, 'rna' => rna_modality }
    {
      'container' => { 'type' => 'h5mu', 'root_encoding_type' => root },
      'file_inventory' => {
        'structure' => { 'groups_present' => %w[mod obs obsm uns] },
        'matrix' => { 'n_obs' => 3, 'n_vars' => 4 },
        'obs' => { 'column_names' => %w[assay_ontology_term_id] },
        'uns' => { 'top_level_keys' => uns_keys, 'entries' => {} }
      },
      'uns' => { 'organism_ontology_term_id' => { 'type' => 'string', 'value' => 'NCBITaxon:9606' },
                 'ensembl_release' => { 'type' => 'string', 'value' => '115' } },
      'multiome' => { 'modalities' => modalities, 'n_obs' => 3, 'modality' => modality }
    }
  end

  # Ensembl genome sequence list for the atac var index check (CHROM and END); nil: no list in ASAP.
  SequencesLookupStub = Struct.new(:list) do
    def genome_sequences_at_release(organism_term:, release:, assembly: nil)
      list
    end
  end

  def sequences_lookup(lengths = { '1' => 10_000 })
    SequencesLookupStub.new(lengths && AsapData::EnsemblGenomeSequences::List.new(fasta: 'H.fa.gz', lengths: lengths))
  end

  def validate(doc, assays: %w[EFO:0030059], lookup: sequences_lookup)
    Scfair::MultiomeStructureValidator.new(
      extract: doc, field_values: { 'obs/assay_ontology_term_id' => assays }, resolver: resolver, lookup: lookup
    ).call
  end

  def failed_fields(result)
    result[:errors].map { |entry| entry[:field] }
  end

  test 'applies only to .h5mu extracts' do
    assert Scfair::MultiomeStructureValidator.applies?(extract)
    refute Scfair::MultiomeStructureValidator.applies?({ 'container' => { 'type' => 'h5ad' } })
    assert_equal({ errors: [], warnings: [], valid_checks: [] },
                 Scfair::MultiomeStructureValidator.new(extract: { 'container' => { 'type' => 'zarr' } }, field_values: {}).call)
  end

  test 'a valid multiome file passes, with the atac var checked under the atac rules' do
    result = validate(extract)
    assert_empty result[:errors], result[:errors].inspect
    fields = result[:valid_checks].map { |entry| entry[:field] }
    %w[file_format.container h5mu.root h5mu.modalities h5mu.obs_index.rna h5mu.obs_index.atac h5mu.uns.global h5mu.uns.rna
       mod/rna/obsm].each { |field| assert_includes fields, field }
    atac_var = result[:valid_checks].select { |entry| entry[:field].start_with?('mod/atac/') }
    assert atac_var.any? { |entry| entry[:field] == 'mod/atac/var/feature_chromosome' && entry[:status] == 'passed' }
    assert atac_var.any? { |entry| entry[:field] == 'mod/atac/var.cross_field.atac.index' && entry[:status] == 'passed' }
    assert atac_var.all? { |entry| entry[:message].start_with?("mod['atac']: ") }
  end

  test 'the raw.var values of mod[atac] follow the atac var rules' do
    raw = lambda do |biotype|
      { 'present' => true, 'x_present' => true,
        'var' => { 'column_names' => %w[feature_biotype feature_chromosome], 'n_vars' => 2, 'index_matches_var' => true,
                   'columns' => { 'feature_biotype' => biotype, 'feature_chromosome' => { 'equal_to_var' => true } } } }
    end
    ok = validate(extract(modality: { 'atac' => atac_modality('raw' => raw.call('equal_to_var' => true)), 'rna' => rna_modality }))
    assert_empty ok[:errors], ok[:errors].inspect
    passed = ok[:valid_checks].find { |e| e[:field] == 'mod/atac/var.cross_field.raw_var.feature_biotype' }
    assert_equal ['passed', 'var.cross_field'], [passed[:status], passed[:check_id]]

    bad = raw.call('equal_to_var' => false, 'diff_rows' => [1], 'diff_values' => ['gene'])
    result = validate(extract(modality: { 'atac' => atac_modality('raw' => bad), 'rna' => rna_modality }))
    entry = result[:errors].find { |e| e[:field] == 'mod/atac/var.cross_field.raw_var.feature_biotype' }
    assert_equal "mod['atac']: raw.var feature_biotype (1 of 2 values differ from var): feature_biotype must be one of: peak, tile " \
                 '(found: gene)', entry[:message]
    # mod['atac'] holds ATAC features whatever the assays: its raw.var needs only the ATAC columns.
    assert_equal 'passed', result[:valid_checks].find { |e| e[:field] == 'mod/atac/var.cross_field.raw_var' }[:status]
  end

  test 'without a sequence list in ASAP the atac var index CHROM and END are not verified (a warning)' do
    result = validate(extract, lookup: sequences_lookup(nil))
    assert_empty result[:errors], result[:errors].inspect
    entries = (result[:valid_checks] + result[:warnings]).select { |e| e[:field] == 'mod/atac/var.cross_field.atac.index' }
    assert entries.any? { |entry| entry[:status] == 'warning' && entry[:message].include?('not verified') }, entries.inspect
  end

  test 'the .h5mu format holds paired assays only' do
    result = validate(extract, assays: %w[EFO:0030059 EFO:0030007])
    entry = result[:errors].find { |e| e[:field] == 'file_format.container' }
    assert_equal 'h5ad.file_format', entry[:check_id]
    assert_match(/every assay_ontology_term_id MUST be a paired assay.*not paired: EFO:0030007/, entry[:message])
  end

  test 'the root must be a MuData object' do
    assert_includes failed_fields(validate(extract(root: 'anndata'))), 'h5mu.root'
  end

  test 'exactly the modalities rna and atac' do
    doc = extract(modalities: %w[atac prot rna], modality: { 'atac' => atac_modality, 'rna' => rna_modality, 'prot' => {} })
    messages = validate(doc)[:errors].select { |e| e[:field] == 'h5mu.modalities' }.map { |e| e[:message] }
    assert(messages.any? { |m| m.include?('Additional modalities MUST NOT be present') && m.include?('prot') })

    doc = extract(modalities: %w[rna], modality: { 'rna' => rna_modality })
    messages = validate(doc)[:errors].select { |e| e[:field] == 'h5mu.modalities' }.map { |e| e[:message] }
    assert(messages.any? { |m| m.include?('missing: atac') })
  end

  test 'modality obs index identical to the global obs index' do
    doc = extract(modality: { 'atac' => atac_modality('obs_index_matches' => false, 'n_obs' => 2), 'rna' => rna_modality })
    entry = validate(doc)[:errors].find { |e| e[:field] == 'h5mu.obs_index.atac' }
    assert_match(/MUST be identical to the global obs index.*2 observations in the modality, 3 in the global obs/, entry[:message])
  end

  test 'core obs columns must not be copied into a modality obs' do
    doc = extract(modality: { 'atac' => atac_modality, 'rna' => rna_modality('obs_column_names' => %w[n_genes donor_id cell_type]) })
    entry = validate(doc)[:errors].find { |e| e[:field] == 'h5mu.obs_columns.rna' }
    assert_match(/MUST NOT be present in mod\['rna'\]\.obs: donor_id, cell_type|cell_type, donor_id/, entry[:message])
  end

  test 'core uns keys stay in the global uns, X_approximate_distribution in the modalities' do
    doc = extract(
      uns_keys: %w[title X_approximate_distribution],
      modality: {
        'atac' => atac_modality('uns_keys' => %w[batch_condition citation rank_genes_groups]),
        'rna' => rna_modality('uns' => { 'X_approximate_distribution' => { 'type' => 'string', 'value' => 'poisson' } })
      }
    )
    errors = validate(doc)[:errors]
    assert_match(/X_approximate_distribution MUST NOT be present in the global uns/, errors.find { |e| e[:field] == 'h5mu.uns.global' }[:message])
    atac = errors.find { |e| e[:field] == 'h5mu.uns.atac' }[:message]
    assert_match(/batch_condition, citation/, atac)
    refute_match(/rank_genes_groups/, atac)
    assert_match(/MUST be one of count, normal \(found: poisson\)/,
                 errors.find { |e| e[:field] == 'h5mu.uns.rna.X_approximate_distribution' }[:message])
  end

  # Maintainer decision 8: {column}_colors sits in the uns of the object whose obs holds the column.
  def colors_entry(values)
    { 'kind' => 'array', 'size' => values.size, 'shape' => [values.size], 'dtype' => 'object', 'values' => values }
  end

  def colors_modality(uns_keys, entries: nil, counts: {})
    entries ||= uns_keys.to_h { |key| [key, colors_entry(%w[red blue])] }
    atac_modality('obs_column_names' => %w[tss_enrichment peak_cluster], 'uns_keys' => uns_keys,
                  'uns_entries' => entries, 'obs_category_counts' => counts)
  end

  test '{column}_colors of a modality obs column sits in that modality uns' do
    counts = { 'peak_cluster' => { 'n_categories' => 2, 'categorical' => true } }
    doc = extract(modality: { 'atac' => colors_modality(%w[peak_cluster_colors], counts: counts), 'rna' => rna_modality })
    result = validate(doc)

    assert_empty result[:errors], result[:errors].inspect
    assert_empty result[:warnings].select { |e| e[:field].start_with?('h5mu.uns') }
    entry = result[:valid_checks].find { |e| e[:field] == 'h5mu.uns.atac.colors' }
    assert_equal 'passed', entry[:status]
    assert_equal "1 {column}_colors key(s) in mod['atac'].uns color columns of mod['atac'].obs", entry[:message]
    assert_equal 'passed', result[:valid_checks].find { |e| e[:field] == 'h5mu.uns.atac' }[:status]
  end

  test '{column}_colors of a global obs column, or of no modality obs column, is not allowed in a modality uns' do
    doc = extract(modality: { 'atac' => colors_modality(%w[assay_ontology_term_id_colors leiden_colors]), 'rna' => rna_modality })
    messages = validate(doc)[:errors].select { |e| e[:field] == 'h5mu.uns.atac.colors' }.map { |e| e[:message] }

    assert_equal [
      "mod['atac'].uns['assay_ontology_term_id_colors']: assay_ontology_term_id is a global obs column, so " \
      'assay_ontology_term_id_colors MUST be stored in the global uns',
      "mod['atac'].uns['leiden_colors']: leiden is not a column of mod['atac'].obs; {column}_colors MUST be stored in the uns " \
      'of the object whose obs holds the column'
    ], messages
  end

  test 'a modality {column}_colors follows the core value rules' do
    counts = { 'peak_cluster' => { 'n_categories' => 3, 'categorical' => true } }
    entries = { 'peak_cluster_colors' => colors_entry(%w[red #0000ff]) }
    doc = extract(modality: { 'atac' => colors_modality(%w[peak_cluster_colors], entries: entries, counts: counts), 'rna' => rna_modality })
    message = validate(doc)[:errors].find { |e| e[:field] == 'h5mu.uns.atac.colors' }[:message]

    assert_equal "mod['atac'].uns: peak_cluster_colors: 2 colors for 3 categories of peak_cluster (needs at least one per category); " \
                 'peak_cluster_colors: all colors MUST use the same color model (CSS4 names or hex)', message

    old = atac_modality('obs_column_names' => %w[peak_cluster], 'uns_keys' => %w[peak_cluster_colors])
    result = validate(extract(modality: { 'atac' => old, 'rna' => rna_modality }))
    assert_empty result[:errors].select { |e| e[:field].start_with?('h5mu.uns') }
    assert_equal ["Not verified: the values of peak_cluster_colors in mod['atac'].uns were not extracted; re-run the check to verify them"],
                 result[:warnings].select { |e| e[:field] == 'h5mu.uns.atac.colors' }.map { |e| e[:message] }
  end

  test 'single-modality embeddings follow the obsm rules' do
    bad = { 'X_lsi' => { 'shape' => [3, 1], 'dtype' => 'float64', 'has_inf' => false, 'has_nan' => false } }
    doc = extract(modality: { 'atac' => atac_modality('obsm' => bad), 'rna' => rna_modality })
    entry = validate(doc)[:errors].find { |e| e[:field].start_with?('mod/atac/obsm') }
    assert_equal 'h5ad.embeddings', entry[:check_id]
    assert_match(/\Amod\['atac'\]: /, entry[:message])
  end

  test 'atac var errors are reported under mod/atac with the atac rules' do
    atac = atac_modality
    atac['var'] = atac['var'].merge('columns' => atac['var']['columns'].merge('feature_biotype' => { 'per_feature_values' => %w[gene gene] }))
    atac['var']['index'] = { 'per_feature_values' => %w[ENSG00000000001 1:300-450] }
    errors = validate(extract(modality: { 'atac' => atac, 'rna' => rna_modality }))[:errors]
    biotype = errors.find { |e| e[:field] == 'mod/atac/var/feature_biotype' }
    assert_match(/feature_biotype must be one of: peak, tile/, biotype[:message])
    assert_equal 'var.required', biotype[:check_id]
    index = errors.find { |e| e[:field] == 'mod/atac/var.cross_field.atac.index' }
    assert_equal 'var.cross_field', index[:check_id]
  end
end
