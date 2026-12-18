# frozen_string_literal: true

require 'test_helper'

class FormSelectDefaultsTest < ActionView::TestCase
  include ApplicationHelper

  test 'blank None only for an optional select without default or none entry' do
    list = [%w[FDR fdr], %w[Bonferroni bonferroni], %w[None none]]
    assert_equal list, form_select_options_with_null({ 'default' => 'fdr' }, list), 'has a default'
    assert_equal list, form_select_options_with_null({}, list), 'list already has none'
    assert_equal [['None', ''], %w[A a]], form_select_options_with_null({}, [%w[A a]])
    assert_equal [['-- pick --', ''], %w[A a]], form_select_options_with_null({ 'null_name' => '-- pick --' }, [%w[A a]])
    assert_equal [%w[A a]], form_select_options_with_null({ 'not_null' => true }, [%w[A a]])
    src = [%w[A a]]
    form_select_options_with_null({}, src)
    assert_equal [%w[A a]], src, 'the attr list is not modified'
  end

  test 'gene set collection defaults: PanglaoDB for heatmap, GO BP then Reactome for enrichment' do
    c = ProjectsController.new
    list = [['DrugBank', '1'], ['GO Biological Processes', '2'], ['PanglaoDB', '3'], ['Reactome', '4']]
    assert_equal '3', c.send(:preferred_gene_set_collection_id, list, 'heatmap')
    assert_equal '2', c.send(:preferred_gene_set_collection_id, list, 'ge')
    assert_equal '4', c.send(:preferred_gene_set_collection_id, list.reject { |l| l[1] == '2' }, 'ge')
    assert_nil c.send(:preferred_gene_set_collection_id, [['DrugBank', '1']], 'heatmap')
    assert_nil c.send(:preferred_gene_set_collection_id, list, 'module_score')
  end
end
