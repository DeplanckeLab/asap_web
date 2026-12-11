# frozen_string_literal: true

require_relative '../services/test_base_without_fixtures'

# The compliance fix form writes Loom global attributes as str, except a numbered ensembl_release, written as an
# int (schema.md ensembl_release: the release number "as an int"; the H5AD export copies the attribute's type).
class ComplianceGlobalAttrOpTest < TestBaseWithoutFixtures
  def op(attr_name, value)
    ComplianceController.new.send(:set_global_attr_op, attr_name, value)
  end

  test 'a numbered ensembl_release is written as an int' do
    assert_equal({ op: 'set_global_attr', attr_name: 'ensembl_release', value: '115', dtype: 'int' },
                 op('ensembl_release', '115'))
  end

  test 'a genebuild date and other attributes are written as str' do
    assert_equal({ op: 'set_global_attr', attr_name: 'ensembl_release', value: '2023_03' }, op('ensembl_release', '2023_03'))
    assert_equal({ op: 'set_global_attr', attr_name: 'title', value: '115' }, op('title', '115'))
  end
end
