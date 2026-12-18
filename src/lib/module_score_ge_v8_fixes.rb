# frozen_string_literal: true

# Fixes of the v8 Module score and Gene enrichment forms (PENDING_DEV_UPDATE.md, D4). Both define their fields in the
# step's method_attrs_json. Patch only: sets the keys below and keeps every other key and field as it is in the
# database. Idempotent: a step already patched is left unchanged.
#
# - Module score: AddModuleScore scores normalized data (java/src/module_score/ModuleScore.java), so the input matrix
#   recommends the normalization outputs (as the heatmap does) instead of the scaled layer; n_bins,
#   n_background_genes and seed fold under "More parameters".
# - Gene enrichment: adj_method description typo, not_null (its list has its own "None" entry, so the form must not
#   add a blank one), and adj_method, min and max fold under "More parameters".
# - Normalization, edgeR TMM: a bulk method (normalization.bulk.v8.R) offered in every project type because its
#   obj_attrs_json had no project_types; restricted to bulk, as Voom, DESeq2 Log and DESeq2 VST already are.
module ModuleScoreGeV8Fixes
  VERSION_ID = 8

  PATCHES = {
    "module_score" => {
      "input_matrix" => { "preferred_source_steps" => ["normalization"] },
      "n_bins" => { "advanced" => true },
      "n_background_genes" => { "advanced" => true },
      "seed" => { "advanced" => true }
    },
    "ge" => {
      "adj_method" => {
        "description" => "Statistical adjustment method for multiple comparisons",
        "not_null" => true,
        "advanced" => true
      },
      "min" => { "advanced" => true },
      "max" => { "advanced" => true }
    }
  }.freeze

  # [step name, method name] of a non-obsolete StdMethod => keys set in its obj_attrs_json
  METHOD_OBJ_ATTRS_PATCHES = {
    %w[normalization tmm] => { "project_types" => ["bulk"] }
  }.freeze

  class << self
    def upsert!(version_id: VERSION_ID)
      summary = { updated: [], unchanged: [], missing: [] }

      PATCHES.each do |step_name, field_patches|
        steps = Step.where(name: step_name, version_id: version_id).order(:id).to_a
        if steps.size != 1
          summary[:missing] << "step:#{step_name} (#{steps.size} rows for version #{version_id})"
          next
        end
        step = steps.first

        attrs = Basic.safe_parse_json(step.method_attrs_json, nil)
        raise "Step##{step.id} #{step_name}: method_attrs_json is not a JSON object" unless attrs.is_a?(Hash)

        changed = []
        field_patches.each do |field, keys|
          unless attrs[field].is_a?(Hash)
            summary[:missing] << "step:#{step_name}##{step.id} field #{field}"
            next
          end
          keys.each do |key, value|
            next if attrs[field][key] == value

            attrs[field] = attrs[field].merge(key => value)
            changed << "#{field}.#{key}"
          end
        end

        if changed.empty?
          summary[:unchanged] << "step:#{step_name}##{step.id}"
        else
          step.update!(method_attrs_json: JSON.pretty_generate(attrs))
          summary[:updated] << "step:#{step_name}##{step.id} (#{changed.join(', ')})"
        end
      end

      patch_method_obj_attrs!(version_id, summary)
      summary
    end

    private

    def patch_method_obj_attrs!(version_id, summary)
      METHOD_OBJ_ATTRS_PATCHES.each do |(step_name, method_name), keys|
        methods = StdMethod.joins(:step)
                           .where(name: method_name, version_id: version_id, obsolete: false,
                                  steps: { name: step_name, version_id: version_id })
                           .order(:id).to_a
        if methods.size != 1
          summary[:missing] << "std_method:#{step_name}/#{method_name} (#{methods.size} rows for version #{version_id})"
          next
        end
        method = methods.first

        obj_attrs = Basic.safe_parse_json(method.obj_attrs_json, {})
        raise "StdMethod##{method.id} #{method_name}: obj_attrs_json is not a JSON object" unless obj_attrs.is_a?(Hash)

        changed = keys.reject { |key, value| obj_attrs[key] == value }
        if changed.empty?
          summary[:unchanged] << "std_method:#{method_name}##{method.id}"
        else
          method.update!(obj_attrs_json: obj_attrs.merge(changed).to_json)
          summary[:updated] << "std_method:#{method_name}##{method.id} (#{changed.keys.map { |k| "obj_attrs_json.#{k}" }.join(', ')})"
        end
      end
    end
  end
end
