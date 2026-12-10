# frozen_string_literal: true

module Scfair
  module OntologySemanticRules
    module_function

    def rules_for(field_name, organism: nil)
      Rules.semantic_rules_for(field_name, organism: organism)
    end

    def label_field_name(term_field_name)
      Rules.label_pairs[term_field_name.to_s]
    end

    def allowed_special_values_for(field_name)
      rules_for(field_name)&.dig(:allowed_special_values) || []
    end

    # Whether identifier satisfies rules (a semantic_rules_for hash) the way OntologySemanticsValidator
    # checks it: allowed_exact passes; otherwise a descendant of one of any_roots (a root itself only
    # with include_roots: true), not in a forbidden branch (the root included), not forbidden_exact.
    # For the fix form's suggestions: a descent the is_a lineage cannot answer falls back to the older
    # lineage (OntologyLineageResolver#descendant_of?) instead of a "not verified" warning.
    def term_allowed?(identifier, rules, resolver)
      return true if rules.blank?

      id = identifier.to_s
      allowed_exact = rules[:allowed_exact].is_a?(Hash) ? rules[:allowed_exact].keys : Array(rules[:allowed_exact])
      allowed_exact = allowed_exact.map(&:to_s)
      return true if allowed_exact.include?(id)
      return false if Array(rules[:forbidden_exact]).map(&:to_s).include?(id)
      return false if Array(rules[:forbidden_branches]).any? { |root| resolver.descendant_of?(id, root.to_s, include_self: true) }

      roots = Array(rules[:any_roots]).map(&:to_s)
      return allowed_exact.empty? if roots.empty?

      include_roots = rules[:include_roots] == true
      roots.any? { |root| resolver.descendant_of?(id, root, include_self: include_roots) }
    end
  end
end
