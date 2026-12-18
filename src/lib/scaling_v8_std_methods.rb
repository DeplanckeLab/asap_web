# frozen_string_literal: true

# Patches the v8 Scaling StdMethods (scaling.v8.R ScaleData [Seurat], scaling.v8.py [Scanpy]). Their definitions exist
# only in the database, so this task changes nothing else in them:
# - adds "Variable features metadata" (--features): only the genes of an HVG output are scaled, as Seurat's ScaleData
#   does with its variable features; the other genes are 0 in the scaled layer (never written, so they take no space).
#   Pre-selected with the HVG output of the chosen input matrix or one of its parent runs, as in the PCA form;
# - folds the Scanpy options Zero center and Max value under "More parameters".
module ScalingV8StdMethods
  VERSION_ID = 8
  STEP_NAME = 'scaling'
  PROGRAM_FRAGMENTS = %w[scaling.v8.R scaling.v8.py].freeze

  FEATURES_ATTR_NAME = 'variable_features_dataset'

  FEATURES_ATTR = {
    'label' => 'Variable features metadata',
    'description' => 'HVG output (0/1 gene flags). Only these genes are scaled, as Seurat\'s ScaleData does by ' \
                     'default; the other genes are 0 in the scaled layer. Leave empty to scale every gene.',
    'widget' => 'input_data',
    'valid_types' => [['dataset'], ['row_mdata'], %w[discrete_mdata numeric_mdata]],
    'default' => nil,
    'dataset_field' => 'output_dataset',
    'constraints' => { 'in_loom' => ['input_matrix'] },
    'requires' => ['input_matrix'],
    'source_steps' => %w[import_metadata hvg],
    'preselect_from_input_lineage' => { 'skip_input_methods' => %w[seurat_sct] },
    'req_data_structure' => 'array',
    'min_nber_items' => 0,
    'max_nber_items' => 1
  }.freeze

  FEATURES_OPT = {
    'opt' => '--features',
    'param_key' => FEATURES_ATTR_NAME,
    'omit_when_null' => true
  }.freeze

  ADVANCED_ATTRS = %w[zero_center max_value].freeze

  class << self
    def upsert!(version_id: VERSION_ID, docker_image_id: nil)
      docker_image = resolve_docker_image!(version_id, docker_image_id)
      step = Step.find_by!(docker_image_id: docker_image.id, name: STEP_NAME)
      summary = { updated: [], unchanged: [], skipped: [] }

      StdMethod.where(docker_image_id: docker_image.id, step_id: step.id).find_each do |sm|
        cmd = Basic.safe_parse_json(sm.command_json, {})
        program = cmd['program'].to_s
        unless PROGRAM_FRAGMENTS.any? { |frag| program.include?(frag) }
          summary[:skipped] << "std_method:#{sm.name}##{sm.id} (program=#{program.inspect})"
          next
        end

        changes = patched_fields(sm)
        if update_record!(sm, changes)
          summary[:updated] << "std_method:#{sm.name}##{sm.id}"
        else
          summary[:unchanged] << "std_method:#{sm.name}##{sm.id}"
        end
      end

      summary
    end

    # New attrs_json, command_json and attr_layout_json of one Scaling StdMethod
    def patched_fields(sm)
      attrs = Basic.safe_parse_json(sm.attrs_json, {})
      attrs = {} unless attrs.is_a?(Hash)
      attrs[FEATURES_ATTR_NAME] = FEATURES_ATTR
      ADVANCED_ATTRS.each do |k|
        attrs[k] = attrs[k].merge('advanced' => true) if attrs[k].is_a?(Hash)
      end

      cmd = Basic.safe_parse_json(sm.command_json, {})
      opts = Array(cmd['opts']).map(&:dup)
      idx = opts.index { |o| o.is_a?(Hash) && o['opt'].to_s == FEATURES_OPT['opt'] }
      if idx
        opts[idx] = FEATURES_OPT.dup
      else
        opts << FEATURES_OPT.dup
      end
      cmd['opts'] = opts

      fields = { attrs_json: JSON.pretty_generate(attrs), command_json: JSON.pretty_generate(cmd) }
      layout = Basic.safe_parse_json(sm.attr_layout_json, nil)
      fields[:attr_layout_json] = JSON.pretty_generate(layout) if layout && add_after_input_matrix!(layout)
      fields
    end

    # Puts the features field right after input_matrix in the layout element that lists it. False when no element
    # lists input_matrix (the form then shows every attr in attrs_json order).
    def add_after_input_matrix!(node)
      case node
      when Array
        node.any? { |e| add_after_input_matrix!(e) }
      when Hash
        list = node['attr_list']
        if list.is_a?(Array) && list.include?('input_matrix')
          list.delete(FEATURES_ATTR_NAME)
          list.insert(list.index('input_matrix') + 1, FEATURES_ATTR_NAME)
          true
        else
          node.values.any? { |v| (v.is_a?(Array) || v.is_a?(Hash)) && add_after_input_matrix!(v) }
        end
      else
        false
      end
    end

    private

    def resolve_docker_image!(version_id, docker_image_id)
      return DockerImage.find(docker_image_id) if docker_image_id.present?

      version = Version.find_by(id: version_id)
      raise "Version #{version_id} not found" unless version

      docker_image = Basic.get_asap_docker(version)
      raise "No asap_run DockerImage for version #{version_id}" unless docker_image

      docker_image
    end

    def update_record!(record, attrs)
      changed = false
      attrs.each do |key, value|
        next if normalize_json_text(record.public_send(key).to_s) == normalize_json_text(value.to_s)

        record.public_send("#{key}=", value)
        changed = true
      end
      record.save! if changed
      changed
    end

    def normalize_json_text(text)
      JSON.generate(JSON.parse(text))
    rescue JSON::ParserError
      text.to_s.strip
    end
  end
end
