# frozen_string_literal: true

require 'minitest/mock'
require_relative 'test_base_without_fixtures'

# schema.md suspension_type: the allowed values are given for "X and its descendants". X itself is an
# exact map entry; descendants come from the schema's is_a lineage (Scfair::OntologyLineageResolver).
class ScfairSuspensionTypeLineageTest < TestBaseWithoutFixtures
  class Rules
    include ScfairSchemaRules
  end

  LineageStub = Struct.new(:edges, :calls) do
    def descendant_of?(term, root, include_self: false)
      calls << [term, root, include_self]
      edges.include?([term, root])
    end
  end

  def resolve(assay, edges)
    stub = LineageStub.new(edges, [])
    result = Scfair::OntologyLineageResolver.stub(:new, stub) { Rules.new.resolve_suspension_type_for_assay(assay) }
    [result, stub.calls]
  end

  test 'an exact map entry does not consult the lineage' do
    result, calls = resolve('EFO:0007045', [])
    assert_equal %w[nucleus], result
    assert_empty calls
  end

  test 'a descendant takes the type of its first listed ancestor, through the strict resolver' do
    # Under ATAC-seq (EFO:0007045) and under spatial transcriptomics (EFO:0008994): spatial is listed first.
    result, calls = resolve('EFO:9990001', [%w[EFO:9990001 EFO:0007045], %w[EFO:9990001 EFO:0008994]])
    assert_equal %w[na], result
    assert(calls.all? { |(_term, _root, include_self)| include_self == false })

    result, = resolve('EFO:9990002', [%w[EFO:9990002 EFO:0007045]])
    assert_equal %w[nucleus], result
  end

  test 'an assay under no listed ancestor has no mapped type' do
    result, calls = resolve('EFO:9990003', [])
    assert_nil result
    assert_equal Scfair::Rules.assay_ancestor_terms.size, calls.size
  end
end
