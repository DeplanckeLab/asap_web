# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

class ScfairVarIndexValidatorTest < TestBaseWithoutFixtures
  SCHEMA_FIELD = Scfair::Rules.var_index_schema_field

  def validate(field_values, format: 'h5ad', gene_policy: nil)
    Scfair::VarIndexValidator.new(field_values: field_values, format: format, gene_policy: gene_policy).call
  end

  LOOM_IDS = %w[ENSMUSG00000102439 ENSMUSG00000102439 ENSMUSG00000102439 __unknown __unknown __unknown
                ENSMUSG00000025900].freeze

  test 'fails when var index series is missing' do
    result = validate({})

    assert_equal 1, result[:errors].size
    assert_equal SCHEMA_FIELD, result[:errors].first[:field]
    assert_match(/missing/i, result[:errors].first[:message])
    assert_match(%r{H5AD file: var/_index}, result[:errors].first[:message])
    refute_match(/var@_index/, result[:errors].first[:message])
  end

  test 'resolves var/_index storage path as var index' do
    result = validate({
      'var/_index#series' => %w[ENSG00000186092 ERCC-00003],
      'var/feature_biotype#series' => %w[gene spike-in]
    })

    assert_empty result[:errors]
    assert result[:valid_checks].any? { |c| c[:field] == SCHEMA_FIELD && c[:status] == 'passed' }
  end

  test 'spike-in identifiers must be one of the 92 ERCC IDs of cms_095047.txt, written exactly' do
    assert_equal 92, Scfair::Rules.ercc_spike_in_ids.size
    %w[ERCC-0003 ERCC-00001 ercc-00002 ERCC-00002.1].each do |id|
      result = validate({
        'var/_index#series' => ['ENSG00000186092', id],
        'var/feature_biotype#series' => %w[gene spike-in]
      })
      format_check = result[:valid_checks].find { |c| c[:field] == 'var.index.format' }

      assert_equal 'failed', format_check&.dig(:status), "#{id}: #{result.inspect}"
      assert(result[:errors].any? { |e| e[:message].include?('92 ERCC identifiers') }, id)
    end
  end

  test 'fails on duplicate identifiers' do
    result = validate({
      'var/_index#series' => %w[ENSG00000186092 ENSG00000186092 ERCC-00002]
    })

    dup_check = result[:valid_checks].find { |c| c[:field] == 'var.index.uniqueness' }
    assert_equal 'failed', dup_check[:status]
  end

  test 'missing presence message points at loom Accession file path without logical @ path' do
    result = validate({}, format: 'loom')

    message = result[:errors].first[:message]
    assert_match(%r{Loom file: /row_attrs/Accession}, message)
    assert_match(/anndata_mapping var_index_key/, message)
    refute_match(%r{row_attrs@Accession}, message)
    refute_match(/see /, message)
  end

  test 'resolves loom Accession column as var index' do
    loom_path = Scfair::Rules.var_index_file_path('loom')
    result = validate(
      {
        "#{loom_path}#series" => %w[ENSG00000186092 ERCC-00002],
        '/row_attrs/feature_biotype#series' => %w[gene spike-in]
      },
      format: 'loom'
    )

    assert_equal '/row_attrs/Accession', loom_path
    assert_empty result[:errors]
    assert result[:valid_checks].any? { |c| c[:field] == SCHEMA_FIELD && c[:status] == 'passed' }
  end

  # ASAP's Accession repeats an Ensembl ID for copies of one gene (R make.unique Flg, Flg.1) and writes __unknown for
  # every gene not found in Ensembl: the failure says which is which and what to do.
  test 'loom uniqueness failure separates repeated Ensembl IDs from genes not found' do
    loom_path = Scfair::Rules.var_index_file_path('loom')
    result = validate(
      { "#{loom_path}#series" => %w[ENSMUSG00000102439 ENSMUSG00000102439 ENSMUSG00000102439 __unknown __unknown
                                    __unknown ENSMUSG00000025900] },
      format: 'loom'
    )

    check = result[:valid_checks].find { |c| c[:field] == 'var.index.uniqueness' }
    assert_equal 'failed', check[:status]
    assert_match(/1 Ensembl gene ID is repeated on several rows/, check[:message])
    assert_match(/ENSMUSG00000102439 on 3 rows/, check[:message])
    assert_match(/3 genes were not found in Ensembl and share the placeholder __unknown/, check[:message])
    assert_match(/one row per gene/, check[:message])
    assert_match(/H5AD export box of the compliance page/, check[:message])
    refute_match(/__unknown on/, check[:message])
  end

  # The project chose how the H5AD export reduces its genes: the loom check passes and says what happens.
  test 'loom with a gene policy passes uniqueness with a note' do
    loom_path = Scfair::Rules.var_index_file_path('loom')
    result = validate({ "#{loom_path}#series" => LOOM_IDS }, format: 'loom', gene_policy: 'keep_max')

    assert_empty result[:errors]
    check = result[:valid_checks].find { |c| c[:field] == 'var.index.uniqueness' }
    assert_equal 'passed', check[:status]
    assert_equal 'The H5AD export writes one row per Ensembl ID (2 genes): 1 Ensembl ID is shared by 3 rows ' \
                 '(the row with the most counts is kept); 3 genes not found in Ensembl are left out. ' \
                 'Choice: keep the most expressed row', check[:message]
  end

  # Keeping every row is no reduction: the loom keeps failing uniqueness, as without a choice.
  test 'keep_all is not a gene policy for the loom check' do
    loom_path = Scfair::Rules.var_index_file_path('loom')
    result = validate({ "#{loom_path}#series" => LOOM_IDS }, format: 'loom', gene_policy: 'keep_all')
    check = result[:valid_checks].find { |c| c[:field] == 'var.index.uniqueness' }
    assert_equal 'failed', check[:status]
    assert_match(/H5AD export box of the compliance page/, check[:message])
  end

  test 'gene policy needs at least one gene found in Ensembl, and does not apply to an H5AD' do
    loom_path = Scfair::Rules.var_index_file_path('loom')
    result = validate({ "#{loom_path}#series" => %w[__unknown __unknown] }, format: 'loom', gene_policy: 'sum')
    check = result[:valid_checks].find { |c| c[:field] == 'var.index.uniqueness' }
    assert_equal 'failed', check[:status]
    assert_match(/None of the 2 genes was found in Ensembl/, check[:message])

    h5ad = validate({ 'var/_index#series' => %w[ENSG00000186092 ENSG00000186092] }, gene_policy: 'keep_max')
    assert_equal 'failed', h5ad[:valid_checks].find { |c| c[:field] == 'var.index.uniqueness' }[:status]
  end

  test 'unknown gene policy is ignored' do
    loom_path = Scfair::Rules.var_index_file_path('loom')
    result = validate({ "#{loom_path}#series" => LOOM_IDS }, format: 'loom', gene_policy: 'mean')
    assert_equal 'failed', result[:valid_checks].find { |c| c[:field] == 'var.index.uniqueness' }[:status]
  end

  test 'repeats renamed by the H5AD export are explained by the format check' do
    result = validate({ 'var/_index#series' => %w[ENSG00000186092 ENSG00000186092-1 __unknown __unknown-1] })

    assert_equal 'passed', result[:valid_checks].find { |c| c[:field] == 'var.index.uniqueness' }[:status]
    format_check = result[:valid_checks].find { |c| c[:field] == 'var.index.format' }
    assert_equal 'failed', format_check[:status]
    assert_match(/ENSG00000186092-1: repeat of ENSG00000186092 renamed by the H5AD export/, format_check[:message])
  end

  # The compliance page offers the gene choice only when the export has something to reduce.
  test 'the result summarises repeated and unknown gene IDs for the report' do
    loom_path = Scfair::Rules.var_index_file_path('loom')
    result = validate({ "#{loom_path}#series" => LOOM_IDS }, format: 'loom')
    assert_equal({ n_genes: 7, n_repeated_ids: 1, n_repeated_rows: 3, n_unknown: 3 }, result[:gene_index])

    unique = validate({ "#{loom_path}#series" => %w[ENSMUSG00000102439 ENSMUSG00000025900] }, format: 'loom')
    assert_equal({ n_genes: 2, n_repeated_ids: 0, n_repeated_rows: 0, n_unknown: 0 }, unique[:gene_index])
    assert_nil validate({}, format: 'loom')[:gene_index], 'no summary without a var index'
  end

  test 'the gene choice is needed only with repeated or unknown gene IDs' do
    refute Scfair::GenePolicy.choice_needed?('n_genes' => 2, 'n_repeated_ids' => 0, 'n_unknown' => 0)
    assert Scfair::GenePolicy.choice_needed?(n_genes: 7, n_repeated_ids: 1, n_unknown: 0)
    assert Scfair::GenePolicy.choice_needed?('n_repeated_ids' => 0, 'n_unknown' => 1)
    assert Scfair::GenePolicy.choice_needed?(nil), 'a report from before gene_index keeps offering the choice'
  end
end
