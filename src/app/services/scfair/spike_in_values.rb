# frozen_string_literal: true

module Scfair
  # The values schema.md fixes for spike-in features (VarCrossFieldValidator::SPIKE_IN_EXPECTED): feature_type
  # "synthetic" and feature_chromosome "na" on the rows whose feature_biotype is "spike-in". The fix form action
  # "Set spike-in values" (rules.yaml fix_form.field_groups[].compute_action spike_ins) and ComplianceAutoFix rewrite
  # those rows only; the gene rows keep their values.
  module SpikeInValues
    ACTION = 'set_spike_in_values'
    COMPUTE_ACTION = 'spike_ins'

    module_function

    def fields
      VarCrossFieldValidator::SPIKE_IN_EXPECTED.keys
    end

    # The value of a spike-in row for a var field path (/row_attrs/feature_chromosome) or field name, nil for another
    # field.
    def expected(field)
      VarCrossFieldValidator::SPIKE_IN_EXPECTED[Rules.obs_field_name_from_path(field.to_s).presence || field.to_s]
    end

    def biotype_path
      Rules.field_path('loom', :var, 'feature_biotype')
    end

    # The validation check of a field (var.cross_field.feature_chromosome).
    def check_id(field)
      "#{VarCrossFieldValidator::CHECK_PREFIX}.#{Rules.obs_field_name_from_path(field.to_s).presence || field}"
    end

    # The LOOM batch op (ComplianceFixApply#execute_batch_loom_operations): writes target from source, with the value
    # of the field on every spike-in row. source and target are HDF5 paths without the leading slash; source is the
    # .bkp.N copy when the column was archived in the same batch, else the column itself.
    def loom_op(field_path, source:, target:)
      value = expected(field_path) or raise ArgumentError, "#{field_path} has no spike-in value"

      { op: 'set_where', source: source, target: target, where: biotype_path.delete_prefix('/'),
        equals: VarCrossFieldValidator::SPIKE_IN_BIOTYPE, value: value }
    end
  end
end
