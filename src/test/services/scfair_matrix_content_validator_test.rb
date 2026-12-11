# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

# schema.md "X (Matrix Layers)" and the assay tables of schema_spatial.md, schema_atac.md, schema_multiome.md (G5).
class ScfairMatrixContentValidatorTest < TestBaseWithoutFixtures
  # EFO ancestors (OLS, 2026-12-10): Visium (EFO:0022857, EFO:0022860), Curio Seeker 3mm (EFO:0920002,
  # bead-based), Xenium (EFO:0920126, other spatial), 10x scATAC-seq (EFO:0030007, unpaired), 10x multiome
  # (EFO:0030059, paired). 10x 3' v3 (EFO:0009922) is neither spatial nor ATAC: the core rows apply.
  LINEAGE = {
    'EFO:0022857' => %w[EFO:0010961 EFO:0008994],
    'EFO:0022860' => %w[EFO:0010961 EFO:0008994],
    'EFO:0920002' => %w[EFO:0920001 EFO:0008994],
    'EFO:0920126' => %w[EFO:0920105],
    'EFO:0030007' => %w[EFO:0010891 EFO:0920117],
    'EFO:0030059' => %w[EFO:0010891 EFO:0920117 EFO:0008913],
    'EFO:0009922' => %w[EFO:0008995 EFO:0010183 EFO:0030080]
  }.freeze

  def resolver
    lineage = LINEAGE
    stub = Object.new
    stub.define_singleton_method(:descendant_of?) { |term, root| term == root || Array(lineage[term]).include?(root) }
    stub
  end

  # A CSR raw matrix of 10 cells x 4 features, 60% zeros, that follows every raw rule.
  def raw_counts(overrides = {})
    {
      'encoding' => 'csr_matrix', 'shape' => [10, 4], 'dtype' => 'float32', 'n_stored' => 16, 'n_values' => 40,
      'n_zeros' => 24, 'n_explicit_zeros' => 0, 'raw_counts' => true, 'n_nonfinite' => 0, 'n_negative' => 0,
      'n_non_integer' => 0, 'non_integer_examples' => [], 'n_empty_rows' => 0, 'empty_row_examples' => [],
      'n_duplicate_rows' => 0, 'duplicate_examples' => []
    }.merge(overrides)
  end

  def normalized(overrides = {})
    {
      'encoding' => 'csr_matrix', 'shape' => [10, 4], 'dtype' => 'float32', 'n_stored' => 16, 'n_values' => 40,
      'n_zeros' => 24, 'n_explicit_zeros' => 0, 'raw_counts' => false
    }.merge(overrides)
  end

  # Matrices as a hash, or as braceless 'path' => summary arguments (string keys land in **paths).
  def validate(matrices = {}, assays: ['EFO:0009922'], fields: {}, format: 'h5ad', extract: {}, **paths)
    matrices = matrices.merge(paths.transform_keys(&:to_s))
    field_values = { 'obs/assay_ontology_term_id' => assays }.merge(fields)
    Scfair::MatrixContentValidator.new(
      extract: { 'matrices' => matrices }.merge(extract), format: format, field_values: field_values, resolver: resolver
    ).call
  end

  def messages(result, key = :errors)
    result[key].map { |entry| entry[:message] }
  end

  test 'normalized X and raw counts that follow the rules pass' do
    result = validate('X' => normalized, 'raw/X' => raw_counts)
    assert_empty result[:errors]
    assert_empty result[:warnings]
    assert(result[:valid_checks].all? { |entry| entry[:check_id] == 'h5ad.matrix_encoding' })
    assert_includes messages(result, :valid_checks), 'raw.X holds raw counts (scRNA-seq rules): non-zero values are positive ' \
                                                     'integers stored as float32; each cell has a non-zero value; no two identical cells'
    assert_includes messages(result, :valid_checks), 'X: csr_matrix, 60.0% zeros'
  end

  test 'a matrix with 50% or more zeros must be CSR with implicit zeros' do
    result = validate(
      'X' => normalized('encoding' => 'array', 'n_zeros' => 20),
      'raw/X' => raw_counts('n_explicit_zeros' => 2),
      'layers/spliced' => normalized('encoding' => 'csc_matrix')
    )
    errors = messages(result)
    assert_includes errors, 'X has 50.0% zero values and is stored as array: a matrix with 50% or more zeros MUST be a scipy.sparse.csr_matrix'
    assert_includes errors, "layers['spliced'] has 60.0% zero values and is stored as csc_matrix: a matrix with 50% or more zeros MUST be a scipy.sparse.csr_matrix"
    assert_includes errors, 'raw.X stores 2 explicit zeros: in a matrix with 50% or more zeros, zeros MUST be implicit (e.g. eliminate_zeros())'
    assert_equal %w[X layers/spliced raw/X].sort, result[:errors].map { |e| e[:field] }.sort
  end

  test 'a dense or CSC matrix with less than 50% zeros passes' do
    result = validate('X' => normalized('encoding' => 'array', 'n_zeros' => 19), 'raw/X' => raw_counts('encoding' => 'csc_matrix', 'n_zeros' => 10))
    assert_empty result[:errors]
  end

  test 'layers and raw.X must have the shape of X' do
    result = validate('X' => normalized, 'raw/X' => raw_counts('shape' => [10, 6]), 'layers/counts' => normalized('shape' => [10, 6]))
    assert_includes messages(result), 'raw.X has shape 10 x 6 and X 10 x 4: all matrix layers MUST have the same shape'
    assert_includes messages(result), "layers['counts'] has shape 10 x 6 and X 10 x 4: all matrix layers MUST have the same shape"
  end

  test 'raw counts must be positive integers stored as float32' do
    result = validate('X' => raw_counts('dtype' => 'int32', 'n_negative' => 1, 'n_non_integer' => 2,
                                        'non_integer_examples' => [0.5, 1.25], 'n_nonfinite' => 3))
    errors = messages(result)
    assert_includes errors, 'X (raw counts): all non-zero values MUST be positive integers; found 1 negative, ' \
                            '2 not integers (e.g. 0.5, 1.25), 3 not finite (NaN or infinity)'
    assert_includes errors, 'X (raw counts): values MUST be stored as numpy.float32; found int32'
  end

  test 'core assays: each cell has a non-zero value and no two cells are identical' do
    result = validate('X' => raw_counts('n_empty_rows' => 2, 'empty_row_examples' => %w[c1 c5],
                                        'n_duplicate_rows' => 1, 'duplicate_examples' => [%w[c0 c3]]))
    errors = messages(result)
    assert_includes errors, 'X (raw counts): each cell MUST contain at least one non-zero value; 2 cells have none (e.g. c1, c5)'
    assert_includes errors, 'X (raw counts): any two cells MUST NOT contain identical values for all their features; ' \
                            '1 cells repeat another one (e.g. c0 = c3)'
  end

  test 'bead-based assays follow the scRNA-seq rules' do
    result = validate({ 'X' => raw_counts('n_duplicate_rows' => 1, 'duplicate_examples' => [%w[b0 b1]]) }, assays: ['EFO:0920002'])
    assert_equal 1, result[:errors].size
    assert_match(/identical values/, result[:errors].first[:message])
  end

  test 'other spatial assays and unpaired scATAC-seq: identical cells are allowed, empty cells are not' do
    matrix = raw_counts('n_duplicate_rows' => 1, 'duplicate_examples' => [%w[a b]])
    %w[EFO:0920126 EFO:0030007].each do |assay|
      assert_empty validate({ 'X' => matrix }, assays: [assay])[:errors], assay
      result = validate({ 'X' => matrix.merge('n_empty_rows' => 1, 'empty_row_examples' => ['a']) }, assays: [assay])
      assert_equal 1, result[:errors].size, assay
      assert_match(/at least one non-zero value/, result[:errors].first[:message])
    end
    passed = messages(validate({ 'X' => raw_counts }, assays: ['EFO:0030007']), :valid_checks)
    assert_includes passed, 'X holds raw counts (unpaired scATAC-seq rules): non-zero values are positive integers stored as float32; ' \
                            'each cell has a non-zero value'
  end

  test 'a paired assay stored as .h5ad follows the scRNA-seq rules' do
    result = validate({ 'X' => raw_counts('n_duplicate_rows' => 1, 'duplicate_examples' => [%w[a b]]) }, assays: ['EFO:0030059'])
    assert_equal 1, result[:errors].size
  end

  test 'Visium with is_single False: each cell has a non-zero value, identical cells allowed' do
    fields = { 'uns/spatial/is_single' => ['false'] }
    matrix = raw_counts('n_duplicate_rows' => 2, 'duplicate_examples' => [%w[a b]])
    assert_empty validate({ 'X' => matrix }, assays: ['EFO:0022857'], fields: fields)[:errors]
    result = validate({ 'X' => matrix.merge('n_empty_rows' => 1, 'empty_row_examples' => ['a']) }, assays: ['EFO:0022857'], fields: fields)
    assert_equal ['X (raw counts): each cell MUST contain at least one non-zero value; 1 cells have none (e.g. a)'], messages(result)
  end

  def visium_single(rows, in_tissue: {}, out_of_tissue: {})
    raw_counts(
      'shape' => [rows, 4], 'n_empty_rows' => 300, 'empty_row_examples' => %w[s1],
      'row_groups' => {
        'in_tissue=1' => { 'n_rows' => 100, 'n_empty_rows' => 0, 'empty_row_examples' => [], 'n_duplicate_rows' => 0,
                           'duplicate_examples' => [] }.merge(in_tissue),
        'in_tissue=0' => { 'n_rows' => rows - 100, 'n_empty_rows' => 300, 'empty_row_examples' => %w[s1],
                           'n_duplicate_rows' => 0, 'duplicate_examples' => [] }.merge(out_of_tissue)
      }
    )
  end

  test 'Visium with is_single True: unfiltered row count and in_tissue rules' do
    fields = { 'uns/spatial/is_single' => ['true'] }
    result = validate({ 'raw/X' => visium_single(4992), 'X' => normalized('shape' => [4992, 4]) }, assays: ['EFO:0022857'], fields: fields)
    assert_empty result[:errors]
    assert_includes messages(result, :valid_checks), 'raw.X holds raw counts (Visium spot-based rules): non-zero values are ' \
                                                     'positive integers stored as float32; unfiltered matrix row count, in_tissue rules'

    result = validate({ 'X' => visium_single(4000) }, assays: ['EFO:0022857'], fields: fields)
    assert_includes messages(result), "X (raw counts): with uns['spatial']['is_single'] True, the unfiltered feature-barcode matrix " \
                                      '(raw_feature_bc_matrix) MUST be used, with 4992 rows for EFO:0022857; found 4000'

    assert_empty validate({ 'X' => visium_single(14_336) }, assays: ['EFO:0022860'], fields: fields)[:errors]
    assert_match(/with 14336 rows for EFO:0022860; found 4992/,
                 messages(validate({ 'X' => visium_single(4992) }, assays: ['EFO:0022860'], fields: fields)).first)

    bad = visium_single(4992, in_tissue: { 'n_empty_rows' => 1, 'empty_row_examples' => ['t1'], 'n_duplicate_rows' => 1,
                                           'duplicate_examples' => [%w[t2 t3]] },
                              out_of_tissue: { 'n_empty_rows' => 4892 })
    errors = messages(validate({ 'X' => bad }, assays: ['EFO:0022857'], fields: fields))
    assert_includes errors, "X (raw counts): each cell with obs['in_tissue'] 1 MUST contain at least one non-zero value; 1 cells have none (e.g. t1)"
    assert_includes errors, "X (raw counts): any two cells with obs['in_tissue'] 1 MUST NOT contain identical values for all their features; " \
                            '1 cells repeat another one (e.g. t2 = t3)'
    assert_includes errors, "X (raw counts): at least one cell with obs['in_tissue'] 0 MUST contain a non-zero value; none of the 4892 cells does"
    assert_equal 3, errors.size
  end

  test 'Visium with is_single True and no in_tissue column: in_tissue rules not verified' do
    result = validate({ 'X' => raw_counts('shape' => [4992, 4]) }, assays: ['EFO:0022857'], fields: { 'uns/spatial/is_single' => ['true'] })
    assert_empty result[:errors]
    assert_equal ["Not verified: obs['in_tissue'] is not available, so the in_tissue rules of X (raw counts) were not checked"],
                 messages(result, :warnings)
  end

  test 'h5mu: mod rna follows the scRNA-seq rules, mod atac the unpaired scATAC-seq rules' do
    duplicated = raw_counts('n_duplicate_rows' => 1, 'duplicate_examples' => [%w[a b]])
    extract = {
      'container' => { 'type' => 'h5mu' },
      'multiome' => { 'modality' => { 'atac' => { 'matrices' => { 'X' => normalized, 'raw/X' => duplicated.merge('dtype' => 'int64') } } } }
    }
    result = validate({ 'X' => normalized, 'raw/X' => duplicated }, assays: ['EFO:0030059'], extract: extract)
    assert_equal %w[mod/atac/raw/X raw/X], result[:errors].map { |e| e[:field] }.sort
    assert_includes messages(result), "mod['atac'].raw.X (raw counts): values MUST be stored as numpy.float32; found int64"
    assert_match(/\Araw\.X \(raw counts\): any two cells/, messages(result).find { |m| m.start_with?('raw.X') })
  end

  test 'h5mu: mod atac without X or raw.X fails; an extract without its matrices is not verified' do
    missing = { 'container' => { 'type' => 'h5mu' }, 'multiome' => { 'modality' => { 'atac' => { 'matrices' => {} } } } }
    result = validate({ 'X' => raw_counts }, assays: ['EFO:0030059'], extract: missing)
    assert_equal ["mod['atac'] has no X and no raw.X: the ATAC modality MUST hold its raw counts (schema_multiome.md, unpaired scATAC-seq row)"],
                 messages(result)

    stale = { 'container' => { 'type' => 'h5mu' }, 'multiome' => { 'modality' => { 'atac' => { 'n_obs' => 3 } } } }
    result = validate({ 'X' => raw_counts }, assays: ['EFO:0030059'], extract: stale)
    assert_empty result[:errors]
    assert_match(/Not verified: the extract holds no matrix summary for mod\['atac'\]/, messages(result, :warnings).first)
  end

  test 'a declared shape the file does not back is reported unreadable' do
    bomb = raw_counts('shape' => [20_000_000, 4], 'readable' => false,
                      'error' => 'declared shape 20000000 x 4 does not match the file: indptr has 7 values (20000001 expected)')
    assert_match(/X could not be read as a matrix \(.*declared shape 20000000 x 4 does not match the file/, messages(validate('X' => bomb)).first)
  end

  test 'an unreadable matrix is an error' do
    result = validate('X' => { 'encoding' => 'dataframe', 'shape' => nil, 'readable' => false })
    assert_equal ['X could not be read as a matrix (encoding dataframe, shape [])'], messages(result)
  end

  test 'without matrix summaries the content is not verified' do
    result = Scfair::MatrixContentValidator.new(extract: {}, format: 'h5ad', field_values: {}, resolver: resolver).call
    assert_empty result[:errors]
    assert_match(/\ANot verified: the extract holds no matrix content summary/, result[:warnings].first[:message])

    loom = Scfair::MatrixContentValidator.new(extract: {}, format: 'loom', field_values: {}, resolver: resolver).call
    assert_equal 'loom.matrix_encoding', loom[:warnings].first[:check_id]
    assert_match(/\ANot verified: the extract holds no matrix content summary for this Loom file/, loom[:warnings].first[:message])
  end

  # Maintainer decision 11: Loom matrices (dense, genes x cells) get the .h5ad content rules in their AnnData
  # role, except the CSR / implicit-zero rule.
  def loom_matrix(summary, loom_path)
    summary.merge('encoding' => 'array', 'orientation' => 'genes_x_cells', 'loom_path' => loom_path).except('n_explicit_zeros')
  end

  def validate_loom(matrices = {}, assays: ['EFO:0009922'], fields: {}, **paths)
    matrices = matrices.merge(paths.transform_keys(&:to_s))
    field_values = { '/col_attrs/assay_ontology_term_id' => assays }.merge(fields)
    Scfair::MatrixContentValidator.new(extract: { 'matrices' => matrices }, format: 'loom', field_values: field_values,
                                       resolver: resolver).call
  end

  test 'Loom: raw counts in /matrix pass, the CSR rule is skipped for the dense Loom matrices' do
    result = validate_loom('X' => loom_matrix(raw_counts('n_zeros' => 30), '/matrix'),
                           'layers/data' => loom_matrix(normalized.except('n_zeros', 'n_values', 'n_stored'), '/layers/data'))
    assert_empty result[:errors]
    assert_empty result[:warnings]
    assert(result[:valid_checks].all? { |entry| entry[:check_id] == 'loom.matrix_encoding' })
    skipped = result[:valid_checks].select { |entry| entry[:status] == 'skipped' }.map { |entry| entry[:message] }
    assert_equal ['X (Loom /matrix): the CSR / implicit-zero rule does not apply to Loom, which stores every matrix dense ' \
                  '(genes x cells); the H5AD export writes CSR',
                  "layers['data'] (Loom /layers/data): the CSR / implicit-zero rule does not apply to Loom, which stores " \
                  'every matrix dense (genes x cells); the H5AD export writes CSR'], skipped
    assert_includes messages(result, :valid_checks), 'X (Loom /matrix) holds raw counts (scRNA-seq rules): non-zero values are ' \
                                                     'positive integers (Loom: storage dtype not checked); each cell has a non-zero value; ' \
                                                     'no two identical cells'
  end

  test 'Loom: the raw rules apply to raw.X from anndata_mapping, or to X, with the assay rows read from col_attrs' do
    result = validate_loom(
      'X' => loom_matrix(normalized, '/layers/X'),
      'raw/X' => loom_matrix(raw_counts('dtype' => 'float64', 'n_duplicate_rows' => 1, 'duplicate_examples' => [%w[c1 c2]]), '/matrix'),
      'layers/spliced' => loom_matrix(normalized('shape' => [10, 3]), '/layers/spliced')
    )
    assert_equal ['raw.X (Loom /matrix) (raw counts): any two cells MUST NOT contain identical values for all their features; ' \
                  '1 cells repeat another one (e.g. c1 = c2)',
                  "layers['spliced'] (Loom /layers/spliced) has shape 10 x 3 and X 10 x 4: all matrix layers MUST have the same shape"].sort,
                 messages(result).sort
    assert(result[:errors].all? { |entry| entry[:check_id] == 'loom.matrix_encoding' })
    # Maintainer decision (2026-12-11): Loom raw counts are checked on their values only; the export stores float32.
    assert_includes messages(result, :valid_checks), "raw.X (Loom /matrix): the numpy.float32 storage rule is not applied to Loom " \
                                                     "(found float64); ASAP's H5AD export stores the raw counts as float32"

    normalized_x = loom_matrix(raw_counts('n_non_integer' => 5, 'non_integer_examples' => [0.5]), '/matrix')
    assert_equal ['X (Loom /matrix) (raw counts): all non-zero values MUST be positive integers; found 5 not integers (e.g. 0.5)'],
                 messages(validate_loom('X' => normalized_x))

    # Other spatial assay from /col_attrs: identical cells allowed; Visium with /attrs/spatial/is_single true: row count.
    duplicated = loom_matrix(raw_counts('n_duplicate_rows' => 2, 'duplicate_examples' => [%w[a b]]), '/matrix')
    assert_empty validate_loom({ 'X' => duplicated }, assays: ['EFO:0920126'])[:errors]
    visium = validate_loom({ 'X' => loom_matrix(visium_single(4000), '/matrix') }, assays: ['EFO:0022857'],
                           fields: { '/attrs/spatial/is_single' => ['true'] })
    assert_match(/\AX \(Loom \/matrix\) \(raw counts\): with uns\['spatial'\]\['is_single'\] True.*4992 rows for EFO:0022857; found 4000/,
                 messages(visium).first)
  end

  test 'Loom: a mapped matrix missing from the file is an error' do
    missing = { 'encoding' => 'array', 'orientation' => 'genes_x_cells', 'loom_path' => '/layers/absent', 'shape' => nil,
                'readable' => false, 'error' => '/layers/absent not found in the Loom file', 'raw_counts' => true }
    result = validate_loom('X' => loom_matrix(normalized, '/matrix'), 'raw/X' => missing)
    assert_equal ['raw.X (Loom /layers/absent) could not be read as a matrix (/layers/absent not found in the Loom file)'], messages(result)
  end
end
