require 'test_helper'

class BasicDeEmptyGroupsTest < ActiveSupport::TestCase
  FakeAnnot = Struct.new(:id, :name, :categories_json)

  def finder(*annots)
    by_id = annots.index_by(&:id)
    ->(id) { by_id[id] }
  end

  # Selection saved under a filter where the lasso covered every visible cell (run #837938).
  def filtered_selection
    FakeAnnot.new(10, '/col_attrs/_umap_1_scanpy_2D.sel_1', { '0' => 0, '1' => 24, '-1' => 922 }.to_json)
  end

  test 'empty Not selected category of a saved selection becomes complementary' do
    h = { 'groups' => [{ 'annot_id' => 10, 'run_id' => 1 }], 'group_ref' => '1', 'group_comp' => '0' }
    errors = Basic.resolve_de_empty_groups!(h, finder(filtered_selection))
    assert_empty errors
    assert_equal '', h['group_comp']
  end

  test 'non-empty Not selected category is kept' do
    annot = FakeAnnot.new(10, 'sel', { '0' => 50, '1' => 24, '-1' => 10 }.to_json)
    h = { 'groups' => [{ 'annot_id' => 10 }], 'group_ref' => '1', 'group_comp' => '0' }
    assert_empty Basic.resolve_de_empty_groups!(h, finder(annot))
    assert_equal '0', h['group_comp']
  end

  test 'errors when the complement of a selection is too small' do
    annot = FakeAnnot.new(10, 'sel', { '0' => 0, '1' => 24, '-1' => 2 }.to_json)
    h = { 'groups' => [{ 'annot_id' => 10 }], 'group_ref' => '1', 'group_comp' => '0' }
    errors = Basic.resolve_de_empty_groups!(h, finder(annot))
    assert_equal 1, errors.size
    assert_match(/complement/, errors.first)
    assert_equal '0', h['group_comp']
  end

  test 'errors on an empty reference group' do
    annot = FakeAnnot.new(10, 'sel', { '0' => 30, '1' => 0 }.to_json)
    h = { 'groups' => [{ 'annot_id' => 10 }], 'group_ref' => '1', 'group_comp' => '' }
    errors = Basic.resolve_de_empty_groups!(h, finder(annot))
    assert_match(/Reference group '1' has 0 cell/, errors.join)
  end

  test 'errors on a too-small compared category of a regular metadata' do
    annot = FakeAnnot.new(10, 'clusters', { '0' => 2, '1' => 24, '2' => 40 }.to_json)
    h = { 'groups' => [{ 'annot_id' => 10 }], 'group_ref' => '1', 'group_comp' => '0' }
    errors = Basic.resolve_de_empty_groups!(h, finder(annot))
    assert_match(/Compared group '0' has 2 cell/, errors.join)
    assert_equal '0', h['group_comp']
  end

  test 'compared group is checked against groups2 when given' do
    a1 = FakeAnnot.new(10, 'clusters', { '1' => 24, '2' => 40 }.to_json)
    a2 = FakeAnnot.new(11, 'batch', { 'A' => 0, 'B' => 64 }.to_json)
    h = { 'groups' => [{ 'annot_id' => 10 }], 'groups2' => [{ 'annot_id' => 11 }],
          'group_ref' => '1', 'group_comp' => 'A' }
    errors = Basic.resolve_de_empty_groups!(h, finder(a1, a2))
    assert_match(/Compared group 'A' has 0 cell\(s\) in batch/, errors.join)
  end

  test 'complementary sentinel, all-vs-rest and unknown counts are left alone' do
    h = { 'groups' => [{ 'annot_id' => 10 }], 'group_ref' => '1',
          'group_comp' => Basic::DE_COMPLEMENTARY_GROUP_VALUE }
    assert_empty Basic.resolve_de_empty_groups!(h, finder(filtered_selection))

    h = { 'groups' => [{ 'annot_id' => 10 }], 'group_ref' => '', 'group_comp' => '' }
    assert_empty Basic.resolve_de_empty_groups!(h, finder(filtered_selection))

    h = { 'groups' => [{ 'annot_id' => 99 }], 'group_ref' => '1', 'group_comp' => '0' }
    assert_empty Basic.resolve_de_empty_groups!(h, finder(filtered_selection))
    assert_equal '0', h['group_comp']
  end

  test 'accepts groups as JSON string and ActionController::Parameters' do
    h = ActionController::Parameters.new(
      'groups' => [{ 'annot_id' => 10, 'run_id' => 1 }], 'group_ref' => '1', 'group_comp' => '0'
    )
    assert_empty Basic.resolve_de_empty_groups!(h, finder(filtered_selection))
    assert_equal '', h['group_comp']

    h = { 'groups' => '[{"annot_id":10}]', 'group_ref' => '1', 'group_comp' => '0' }
    assert_empty Basic.resolve_de_empty_groups!(h, finder(filtered_selection))
    assert_equal '', h['group_comp']
  end
end
