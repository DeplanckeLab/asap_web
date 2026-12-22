# frozen_string_literal: true

# The write path of the compliance fix form, shared by ComplianceController (the form) and ComplianceAutoFix (fixes
# applied without a person): apply_compliance_fixes and the LOOM / Annot helpers it uses, moved verbatim from the
# controller.
module ComplianceFixApply
  include ComplianceFixAnnotChanges

  # The write path of the fix form, without a request (ComplianceController#apply_project_fix, ComplianceAutoFix):
  # checks the previous-metadata choice (MetadataRewritePolicyGate: archive keeps .bkp.N, delete), plans and writes
  # every fix to the validated loom in one batch, records Annots and compliance mappings, then applies the same fixes
  # to the cell- and gene-filtered looms. Fixes computed from the matrices are only listed (computed_paths): the
  # caller runs ComplianceComputedFixJob, which validates at the end.
  # Returns { status: 'ok', applied:, errors:, computed_paths:, n_files: }, or status 'requires_choice'
  # (dependents:, options:), 'error' (message:) or 'nothing' (message:, errors:).
  def apply_compliance_fixes(project, loom_path, fixes, previous_metadata_policy: nil)
    fixes = fixes.to_h.with_indifferent_access
    applied = []
    errors = []
    t_total = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    policy = previous_metadata_policy
    changed_paths = fixes.filter_map do |field_path, fix_data|
      next if fix_data[:action].blank? || fix_data[:action] == 'skip'
      field_path.to_s.presence
    end.uniq
    existing_annots = project.annots.where(name: changed_paths, latest_version: true).to_a
    if existing_annots.any?
      loom_relative = existing_annots.map(&:filepath).find(&:present?) || File.basename(loom_path.to_s)
      gate = MetadataRewritePolicyGate.call(
        project: project,
        annots: existing_annots,
        loom_file: loom_relative,
        previous_metadata_policy: policy
      )
      if gate[:requires_choice]
        return { status: 'requires_choice', dependents: gate[:dependents], options: gate[:options] }
      end
      return { status: 'error', message: gate[:error], http_status: :unprocessable_entity } unless gate[:ok]
    end

    # ── Phase 1: Plan all LOOM operations and DB changes ──
    # Build a list of batched LOOM operations and corresponding DB change descriptors,
    # without executing any Python/Docker calls yet.
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    loom_ops = []          # Array of hashes for execute_batch_loom_operations
    db_changes = []        # Array of { field_path:, action:, ... } describing DB work
    versioned_paths = {}   # { original_path => archive_path }
    computed_paths = []    # fields computed from the data in the background (ComplianceComputedFixJob)

    fixes.each do |field_path, fix_data|
      next if fix_data[:action].blank? || fix_data[:action] == 'skip'

      action = fix_data[:action]
      field_path = field_path.to_s

      if action == ComplianceComputedFixJob::ACTION
        if ComplianceComputedFixJob.computable_fields.key?(field_path)
          computed_paths << field_path
        else
          errors << { field: field_path, message: "#{field_path} cannot be computed from the matrices" }
        end
        next
      end

      begin
        plan = plan_field_fix(project, loom_path, field_path, action, fix_data, versioned_paths)
        next unless plan

        loom_ops.concat(plan[:loom_ops])
        db_changes << plan[:db_change]
      rescue StandardError => e
        Rails.logger.error("[Compliance Fix] Error planning #{field_path}: #{e.message}")
        errors << { field: field_path, message: e.message }
      end
    end
    Rails.logger.info("[Compliance Fix TIMING] Phase 1 (planning): #{(Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0).round(2)}s -- #{db_changes.size} fields planned, #{loom_ops.size} LOOM ops")

    if loom_ops.blank? && computed_paths.empty?
      return { status: 'nothing', message: 'No changes were applied.', errors: errors }
    end

    # Append read_categories ops so we can read back freshly written data
    # in the same Docker call (saves a separate Python invocation).
    written_field_paths = db_changes.map { |c| c[:field_path] }.uniq
    cat_op_start = loom_ops.size
    written_field_paths.each do |fp|
      loom_ops << { op: 'read_categories', field: strip_leading_slash(fp), field_path: fp }
    end

    # ── Phase 2: Execute all LOOM operations in one batch ──
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Rails.logger.info("[Compliance Fix] Executing #{loom_ops.size} LOOM operations in a single batch (#{cat_op_start} writes + #{written_field_paths.size} category reads)")
    batch_results = execute_batch_loom_operations(loom_path, loom_ops)
    Rails.logger.info("[Compliance Fix TIMING] Phase 2 (LOOM batch Docker+Python): #{(Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0).round(2)}s")

    return { status: 'error', message: 'LOOM batch operation failed.', errors: errors } unless batch_results

    # Check for per-operation errors (write ops only)
    batch_results.each do |idx, result|
      next if idx >= cat_op_start
      if result['status'] == 'error'
        op = loom_ops[idx]
        Rails.logger.error("[Compliance Fix] Batch op ##{idx} (#{op[:op]}) failed: #{result['reason']}")
      end
    end

    # ── Phase 2b: Extract categories from batch results ──
    field_categories = {}
    written_field_paths.each_with_index do |fp, i|
      cat_result = batch_results[cat_op_start + i]
      next unless cat_result && cat_result['status'] == 'ok' && cat_result['categories']
      field_categories[fp] = {
        categories_json: cat_result['categories'].to_json,
        list_cat_json: cat_result['list_cats'].to_json,
        nber_cats: cat_result['nber_cats']
      }
    end

    # ── Phase 3: Apply DB changes ──
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    relative_path = loom_path.sub(%r{\A.*/#{project.user_id}/#{project.key}/}, '')

    db_changes.each do |change|
      begin
        apply_db_changes_for_field(project, relative_path, change, field_categories)
        applied << change[:applied_entry]
      rescue StandardError => e
        Rails.logger.error("[Compliance Fix] DB error for #{change[:field_path]}: #{e.message}")
        errors << { field: change[:field_path], message: e.message }
      end
    end
    Rails.logger.info("[Compliance Fix TIMING] Phase 3 (DB changes): #{(Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0).round(2)}s -- #{applied.size} applied")

    # Record compliance mappings for tracking how metadata vectors are generated
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    if applied.any?
      record_compliance_mappings(project, applied, fixes)
    end
    Rails.logger.info("[Compliance Fix TIMING] Phase 4 (compliance mappings): #{(Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0).round(2)}s")

    unless applied.any? || computed_paths.any?
      return { status: 'nothing', message: 'No changes were applied.', errors: errors }
    end

    # Apply fixes to all LOOM file variants (cell-filtered, gene-filtered).
    # Pass versioned_paths from the main pass so variants use the same archive paths.
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    apply_fixes_to_loom_variants(project, loom_path, applied, fixes, versioned_paths)
    Rails.logger.info("[Compliance Fix TIMING] Phase 5 (LOOM variants): #{(Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0).round(2)}s")
    Rails.logger.info("[Compliance Fix TIMING] TOTAL (apply_compliance_fixes): #{(Process.clock_gettime(Process::CLOCK_MONOTONIC) - t_total).round(2)}s")

    { status: 'ok', applied: applied, errors: errors, computed_paths: computed_paths,
      n_files: count_loom_variants(project, loom_path) }
  end

  # Apply the same fixes to all LOOM file variants (cell-filtered, gene-filtered).
  # The main loom_path has already been fixed; this replicates fixes to variants.
  # DB updates (Annot records, Run JSON) were already done for the main file,
  # so only LOOM operations are performed here -- one batch per variant file.
  def apply_fixes_to_loom_variants(project, main_loom_path, applied, fixes, main_versioned_paths)
    all_loom_files = find_project_loom_files(project)
    variant_files = all_loom_files.reject { |f| File.realpath(f) == File.realpath(main_loom_path) }

    return if variant_files.empty?

    Rails.logger.info("[Compliance Fix] Applying fixes to #{variant_files.size} LOOM #{variant_files.size == 1 ? 'variant' : 'variants'} in a single batch")

    # Build operations list for each variant (identical ops, different files)
    file_ops = {}
    variant_files.each do |variant_path|
      variant_versioned = {}
      ops = []

      applied.each do |entry|
        field_path = entry[:field]
        action = entry[:action]
        fix_data = fixes[field_path] || {}
        field_hdf5 = strip_leading_slash(field_path)

        archive_path = main_versioned_paths[field_path]
        if archive_path && !variant_versioned[field_path]
          ops << { op: 'rename', from: field_hdf5, to: strip_leading_slash(archive_path) }
          variant_versioned[field_path] = archive_path
        end

        if action == 'mapped'
          source_path = entry[:source] || fix_data[:source].to_s.strip
          next if source_path.blank?
          actual_source = adjust_source_if_versioned(source_path, variant_versioned)
          ops << { op: 'copy', source: strip_leading_slash(actual_source), target: field_hdf5 }

        elsif action == 'resolve_paired'
          source_path = entry[:source] || fix_data[:source].to_s.strip
          resolve_map_json = fix_data[:resolve_map].to_s.strip
          next if source_path.blank? || resolve_map_json.blank?
          actual_source = adjust_source_if_versioned(source_path, variant_versioned)
          resolve_map = begin
            JSON.parse(resolve_map_json)
          rescue JSON::ParserError
            {}
          end
          ops << { op: 'resolve_paired', source: strip_leading_slash(actual_source), target: field_hdf5, map: resolve_map }

        elsif action == 'set_value'
          value = entry[:value] || fix_data[:value].to_s.strip
          next if value.blank?
          if field_path.start_with?('/attrs/')
            attr_name = field_path.sub(%r{\A/attrs/}, '')
            ops << set_global_attr_op(attr_name, value)
          else
            ops << { op: 'set_value', target: field_hdf5, value: value }
          end

        elsif action == Scfair::SpikeInValues::ACTION
          source = adjust_source_if_versioned(field_path, variant_versioned)
          ops << Scfair::SpikeInValues.loom_op(field_path, source: strip_leading_slash(source), target: field_hdf5)
        end
      end

      file_ops[variant_path] = ops if ops.any?
    end

    return if file_ops.empty?

    # Execute all variant files in a single Docker+Python call
    results = execute_multi_file_loom_operations(file_ops)
    if results
      results.each do |path, file_results|
        file_results.each do |idx, result|
          if result['status'] == 'error'
            Rails.logger.error("[Compliance Fix] Variant op ##{idx} failed on #{path}: #{result['reason']}")
          end
        end
      end
    else
      Rails.logger.error("[Compliance Fix] Multi-file batch failed entirely")
    end
  end

  # Count total LOOM files (main + variants) for the progress message
  def count_loom_variants(project, main_loom_path)
    all_loom_files = find_project_loom_files(project)
    all_loom_files.size
  end

  # Find the primary loom file for validation (parsing/output.loom)
  def find_project_loom_path(project)
    return nil unless project.respond_to?(:key) && project.respond_to?(:user_id)
    return nil unless project.key.present? && project.user_id.present?

    user_data_dir = ENV.fetch('USER_DATA_DIR', '/data/asap2/projects')
    
    # Primary location: parsing/output.loom
    parsing_output = File.join(user_data_dir, project.user_id.to_s, project.key, 'parsing', 'output.loom')
    return parsing_output if File.exist?(parsing_output)
    
    # Find any loom file in the project directory
    project_dir = File.join(user_data_dir, project.user_id.to_s, project.key)
    if File.directory?(project_dir)
      loom_files = Dir.glob(File.join(project_dir, '**', '*.loom'))
      return loom_files.first if loom_files.any?
    end
    
    nil
  end

  # Load compliance field group definitions from rules.yaml (fix_form.field_groups).
  # Joins ontology_term_type_id from OntologyTermType for paired ontology fields only.
  # With a validation result, feature_biotype offers peak / tile for an unpaired scATAC-seq dataset.
  def load_field_groups(validation_result = nil)
    ott_id_map = OntologyTermType.where(field_group_id: ontology_pair_field_group_ids)
                                 .pluck(:field_group_id, :id)
                                 .to_h
    Scfair::FixFormFieldGroupsBuilder.call(ontology_term_type_id_map: ott_id_map,
                                           atac_features: fix_form_atac_features?(validation_result))
  end

  # True when the validated var holds ATAC features (unpaired scATAC-seq dataset, atac schema).
  def fix_form_atac_features?(validation_result)
    return false if validation_result.blank?

    values = validation_result[:field_values] || validation_result['field_values']
    return false if values.blank?

    format = (validation_result[:format] || validation_result['format'] || 'loom').to_s
    Scfair::AssayProjectTypeHelper.atac_feature_var?(values.to_h.transform_keys(&:to_s), format)
  rescue StandardError => e
    Rails.logger.warn("[Compliance Fix] ATAC feature detection failed: #{e.message}")
    false
  end

  def ontology_pair_field_group_ids
    Scfair::Rules.fix_form_field_group_definitions
                 .select { |entry| entry[:field_kind] == :ontology_pair }
                 .map { |entry| entry[:id].to_s }
  end

  # Plan LOOM operations and DB changes for a single field fix.
  # Returns { loom_ops: [...], db_change: { ... } } or nil if nothing to do.
  # Does NOT execute any Python calls -- only builds the operations list.
  #
  # If an Annot already exists at the field path, always archive it to .bkp.N and
  # create a new Annot at the canonical name. In-place overwrite would reuse the
  # same annot_id while categories change, which breaks stable category references
  # (compose operands, CLA cat_idx, etc.).
  def plan_field_fix(project, loom_path, field_path, action, fix_data, versioned_paths)
    ops = []

    # -- Determine versioning / archiving needs --
    current_annot = project.annots.find_by(name: field_path, latest_version: true)
    field_hdf5 = strip_leading_slash(field_path)

    archive_path = nil
    next_version = 1
    skip_versioning = false

    if current_annot
      current_version = current_annot.version_nber || 0
      next_version = current_version + 1
      archive_path = MetadataCollisionBackupNaming.next_path(project, field_path)

      unless versioned_paths[field_path]
        ops << { op: 'rename', from: field_hdf5, to: strip_leading_slash(archive_path) }
        versioned_paths[field_path] = archive_path
      else
        archive_path = versioned_paths[field_path]
      end
    end

    # -- Build the write operation --
    if action == 'map_from'
      source_path = fix_data[:source].to_s.strip
      return nil if source_path.blank?
      actual_source = adjust_source_if_versioned(source_path, versioned_paths)
      ops << { op: 'copy', source: strip_leading_slash(actual_source), target: field_hdf5 }

      # Store the actual source path (which may be .bkp.N after archiving) so the
      # recorded mapping points to where the original data really lives.
      applied_entry = { field: field_path, action: 'mapped', source: actual_source }

    elsif action == 'resolve_paired'
      source_path = fix_data[:source].to_s.strip
      resolve_map_json = fix_data[:resolve_map].to_s.strip
      return nil if source_path.blank? || resolve_map_json.blank?
      actual_source = adjust_source_if_versioned(source_path, versioned_paths)
      resolve_map = begin
        JSON.parse(resolve_map_json)
      rescue JSON::ParserError
        {}
      end
      ops << { op: 'resolve_paired', source: strip_leading_slash(actual_source), target: field_hdf5, map: resolve_map }

      applied_entry = { field: field_path, action: 'resolve_paired', source: actual_source }

    elsif action == 'set_value'
      value = fix_data[:value].to_s.strip
      return nil if value.blank?

      if field_path.start_with?('/attrs/')
        attr_name = field_path.sub(%r{\A/attrs/}, '')
        ops << set_global_attr_op(attr_name, value)
      else
        ops << { op: 'set_value', target: field_hdf5, value: value }
      end

      applied_entry = { field: field_path, action: 'set_value', value: value }

    elsif action == Scfair::SpikeInValues::ACTION
      # Only the spike-in rows change: the column is rewritten from itself (from its .bkp.N copy when archived above).
      source = adjust_source_if_versioned(field_path, versioned_paths)
      ops << Scfair::SpikeInValues.loom_op(field_path, source: strip_leading_slash(source), target: field_hdf5)

      applied_entry = { field: field_path, action: action, value: Scfair::SpikeInValues.expected(field_path) }

    else
      return nil
    end

    {
      loom_ops: ops,
      db_change: {
        field_path: field_path,
        action: action,
        current_annot: current_annot,
        archive_path: archive_path,
        next_version: next_version,
        skip_versioning: skip_versioning,
        applied_entry: applied_entry
      }
    }
  end

  # Strip leading slash for HDF5 path usage
  def strip_leading_slash(path)
    path.start_with?('/') ? path[1..] : path
  end

  # Adjust source_path if the source field was versioned earlier in the same batch.
  # Returns the versioned path if found, otherwise the original source_path.
  def adjust_source_if_versioned(source_path, versioned_paths)
    return source_path if source_path.blank?
    versioned_paths[source_path] || source_path
  end

  # The op writing a Loom global attribute (/attrs/<attr_name>). Values are written as str, except a numbered
  # ensembl_release, written as an int64 scalar like parse.v8.py writes it (the H5AD export copies the attribute's
  # type to uns). Scfair::UnsEnsemblValidator accepts a release number as an int or as a digit str; a "YYYY_MM"
  # genebuild date stays a str.
  def set_global_attr_op(attr_name, value)
    op = { op: 'set_global_attr', attr_name: attr_name, value: value }
    op[:dtype] = 'int' if attr_name.to_s == 'ensembl_release' && Scfair::UnsEnsemblValidator.release_number?(value)
    op
  end

  # Execute a batch of LOOM operations in a single Docker/Python invocation.
  # All operations share one h5py.File open, one Python startup, and one Docker exec.
  #
  # operations: array of hashes, each with an 'op' key and operation-specific fields:
  #   { op: 'check_exists', field: 'col_attrs/tissue' }
  #   { op: 'rename', from: 'col_attrs/tissue', to: 'col_attrs/tissue.bkp.1' }
  #   { op: 'copy', source: 'col_attrs/tissue.bkp.1', target: 'col_attrs/tissue' }
  #   { op: 'resolve_paired', source: 'col_attrs/X', target: 'col_attrs/Y', map: { ... } }
  #   { op: 'set_value', target: 'col_attrs/sex', value: 'female' }
  #   { op: 'set_global_attr', attr_name: 'title', value: 'My Dataset' }
  #   { op: 'set_global_attr', attr_name: 'ensembl_release', value: '115', dtype: 'int' }  (see set_global_attr_op)
  #   { op: 'set_where', source: 'row_attrs/feature_chromosome', target: 'row_attrs/feature_chromosome',
  #     where: 'row_attrs/feature_biotype', equals: 'spike-in', value: 'na' }  (Scfair::SpikeInValues.loom_op)
  #
  # Returns a hash with results per operation index: { 0 => { "status" => "ok" }, ... }
  # On total failure returns nil.
  def execute_batch_loom_operations(loom_path, operations)
    return {} if operations.blank?

    # Embed the operations JSON as a base64-encoded string in the script
    # to avoid escaping issues with quotes, backslashes, etc.
    ops_b64 = Base64.strict_encode64(operations.to_json)

    python_script = <<~PYTHON
      import h5py
      import numpy as np
      import json
      import sys
      import base64
      from collections import Counter

      def decode(v):
          return v.decode() if hasattr(v, 'decode') else str(v)

      # set_where (Scfair::SpikeInValues.loom_op): target = source, with value on the rows where the where column
      # equals equals. Returns (True, rows changed) or (False, reason).
      def set_where(f, op):
          source, target, where = op['source'], op['target'], op['where']
          if source not in f:
              return False, 'source not found: ' + source
          if where not in f:
              return False, 'condition column not found: ' + where
          vals = [decode(v) for v in f[source][:]]
          cond = [decode(v) for v in f[where][:]]
          if len(vals) != len(cond):
              return False, 'source and condition column lengths differ'
          changed = 0
          out = []
          for v, c in zip(vals, cond):
              if c == op['equals'] and v != op['value']:
                  out.append(op['value'])
                  changed += 1
              else:
                  out.append(v)
          if target in f:
              del f[target]
          f.create_dataset(target, data=np.array(out, dtype=h5py.special_dtype(vlen=str)))
          return True, changed

      loom_path = sys.argv[1]
      ops = json.loads(base64.b64decode(sys.argv[2]).decode('utf-8'))
      results = {}

      with h5py.File(loom_path, 'r+') as f:
          n_cells = f['matrix'].shape[1]
          for i, op in enumerate(ops):
              key = str(i)
              try:
                  kind = op['op']

                  if kind == 'check_exists':
                      field = op['field']
                      exists = field in f
                      results[key] = {'status': 'ok', 'exists': exists}

                  elif kind == 'rename':
                      old = op['from']
                      new = op['to']
                      if old not in f:
                          results[key] = {'status': 'skip', 'reason': 'source not found'}
                      else:
                          if new in f:
                              del f[new]
                          f[new] = f[old][:]
                          del f[old]
                          results[key] = {'status': 'ok'}

                  elif kind == 'copy':
                      source = op['source']
                      target = op['target']
                      if source not in f:
                          results[key] = {'status': 'error', 'reason': 'source not found: ' + source}
                      else:
                          data = f[source][:]
                          if target in f:
                              del f[target]
                          f.create_dataset(target, data=data)
                          results[key] = {'status': 'ok'}

                  elif kind == 'resolve_paired':
                      source = op['source']
                      target = op['target']
                      resolve_map = op['map']
                      if source not in f:
                          results[key] = {'status': 'error', 'reason': 'source not found: ' + source}
                      else:
                          src_data = f[source][:]
                          if src_data.dtype.kind in ('S', 'O'):
                              src_data = np.array([v.decode('utf-8') if isinstance(v, bytes) else str(v) for v in src_data])
                          else:
                              src_data = np.array([str(v) for v in src_data])
                          resolved = np.array([resolve_map.get(val, val) for val in src_data], dtype=h5py.special_dtype(vlen=str))
                          if target in f:
                              del f[target]
                          f.create_dataset(target, data=resolved)
                          results[key] = {'status': 'ok'}

                  elif kind == 'set_value':
                      target = op['target']
                      value = op['value']
                      if target.startswith('row_attrs/'):
                          n = f['matrix'].shape[0]
                      elif target.startswith('col_attrs/'):
                          n = f['matrix'].shape[1]
                      else:
                          n = f['matrix'].shape[1]
                      if target in f:
                          del f[target]
                      f.create_dataset(target, data=np.array([value] * n, dtype=h5py.special_dtype(vlen=str)))
                      results[key] = {'status': 'ok'}

                  elif kind == 'set_global_attr':
                      attr_name = op['attr_name']
                      value = op['value']
                      as_int = op.get('dtype') == 'int'
                      if as_int:
                          value = np.int64(int(value))
                      f.attrs[attr_name] = value
                      attrs_path = 'attrs/' + attr_name
                      if attrs_path in f:
                          del f[attrs_path]
                      if as_int:
                          f.create_dataset(attrs_path, data=value)
                      else:
                          f.create_dataset(attrs_path, data=np.array([value], dtype=h5py.special_dtype(vlen=str)))
                      results[key] = {'status': 'ok'}

                  elif kind == 'set_where':
                      ok, info = set_where(f, op)
                      results[key] = {'status': 'ok', 'n_changed': info} if ok else {'status': 'error', 'reason': info}

                  elif kind == 'read_categories':
                      field = op['field']
                      if field not in f:
                          results[key] = {'status': 'skip', 'reason': 'field not found'}
                      else:
                          vals = f[field][:]
                          counts = Counter(decode(v) for v in vals)
                          categories = {k: int(c) for k, c in counts.items()}
                          keys = list(categories.keys())
                          nber_int = sum(1 for k in keys if k.lstrip('-').isdigit())
                          nber_float = 0
                          if nber_int != len(keys):
                              for k in keys:
                                  try:
                                      float(k)
                                      nber_float += 1
                                  except ValueError:
                                      pass
                          if nber_int == len(keys):
                              list_cats = sorted(keys, key=lambda x: int(x))
                          elif nber_float == len(keys):
                              list_cats = sorted(keys, key=lambda x: float(x))
                          else:
                              list_cats = sorted(keys)
                          results[key] = {
                              'status': 'ok',
                              'categories': categories,
                              'list_cats': list_cats,
                              'nber_cats': len(categories)
                          }

                  else:
                      results[key] = {'status': 'error', 'reason': 'unknown op: ' + kind}

              except Exception as e:
                  results[key] = {'status': 'error', 'reason': str(e)}

      print(json.dumps(results))
    PYTHON

    container = ENV.fetch('ASAP_RUN_CONTAINER')
    cmd_parts = ['docker', 'exec', '-i', container, 'python3', '-', loom_path, ops_b64]

    begin
      stdout, stderr, status = Open3.capture3(*cmd_parts, stdin_data: python_script)

      unless status.success?
        Rails.logger.error("[Compliance Fix] Batch Python failed: #{stderr}")
        return nil
      end

      results = JSON.parse(stdout.strip)
      results.transform_keys(&:to_i)
    rescue JSON::ParserError => e
      Rails.logger.error("[Compliance Fix] Batch result parse error: #{e.message} -- stdout: #{stdout}")
      nil
    rescue StandardError => e
      Rails.logger.error("[Compliance Fix] Batch execution error: #{e.message}")
      nil
    end
  end

  # Execute LOOM operations across multiple files in a single Docker+Python call.
  # file_ops is a hash: { "/path/to/variant1.loom" => [ops], "/path/to/variant2.loom" => [ops] }
  # Returns a hash: { "/path/to/variant1.loom" => { 0 => {status:...}, ... }, ... }
  def execute_multi_file_loom_operations(file_ops)
    return {} if file_ops.blank?

    payload_b64 = Base64.strict_encode64(file_ops.to_json)

    python_script = <<~PYTHON
      import h5py
      import numpy as np
      import json
      import sys
      import base64

      def decode(v):
          return v.decode() if hasattr(v, 'decode') else str(v)

      # set_where (Scfair::SpikeInValues.loom_op): target = source, with value on the rows where the where column
      # equals equals. Returns (True, rows changed) or (False, reason).
      def set_where(f, op):
          source, target, where = op['source'], op['target'], op['where']
          if source not in f:
              return False, 'source not found: ' + source
          if where not in f:
              return False, 'condition column not found: ' + where
          vals = [decode(v) for v in f[source][:]]
          cond = [decode(v) for v in f[where][:]]
          if len(vals) != len(cond):
              return False, 'source and condition column lengths differ'
          changed = 0
          out = []
          for v, c in zip(vals, cond):
              if c == op['equals'] and v != op['value']:
                  out.append(op['value'])
                  changed += 1
              else:
                  out.append(v)
          if target in f:
              del f[target]
          f.create_dataset(target, data=np.array(out, dtype=h5py.special_dtype(vlen=str)))
          return True, changed

      payload = json.loads(base64.b64decode(sys.argv[1]).decode('utf-8'))
      all_results = {}

      for loom_path, ops in payload.items():
          file_results = {}
          try:
              with h5py.File(loom_path, 'r+') as f:
                  n_cells = f['matrix'].shape[1]
                  for i, op in enumerate(ops):
                      key = str(i)
                      try:
                          kind = op['op']

                          if kind == 'rename':
                              old = op['from']
                              new = op['to']
                              if old not in f:
                                  file_results[key] = {'status': 'skip', 'reason': 'source not found'}
                              else:
                                  if new in f:
                                      del f[new]
                                  # Support both scalar (shape ()) and vector datasets.
                                  # Length-1 /attrs/* strings are common in ASAP looms.
                                  data = f[old][()]
                                  f.create_dataset(new, data=data)
                                  del f[old]
                                  file_results[key] = {'status': 'ok'}

                          elif kind == 'copy':
                              source = op['source']
                              target = op['target']
                              if source not in f:
                                  file_results[key] = {'status': 'error', 'reason': 'source not found: ' + source}
                              else:
                                  data = f[source][:]
                                  if target in f:
                                      del f[target]
                                  f.create_dataset(target, data=data)
                                  file_results[key] = {'status': 'ok'}

                          elif kind == 'resolve_paired':
                              source = op['source']
                              target = op['target']
                              resolve_map = op['map']
                              if source not in f:
                                  file_results[key] = {'status': 'error', 'reason': 'source not found: ' + source}
                              else:
                                  src_data = f[source][:]
                                  if src_data.dtype.kind in ('S', 'O'):
                                      src_data = np.array([v.decode('utf-8') if isinstance(v, bytes) else str(v) for v in src_data])
                                  else:
                                      src_data = np.array([str(v) for v in src_data])
                                  resolved = np.array([resolve_map.get(val, val) for val in src_data], dtype=h5py.special_dtype(vlen=str))
                                  if target in f:
                                      del f[target]
                                  f.create_dataset(target, data=resolved)
                                  file_results[key] = {'status': 'ok'}

                          elif kind == 'set_value':
                              target = op['target']
                              value = op['value']
                              if target.startswith('row_attrs/'):
                                  n = f['matrix'].shape[0]
                              elif target.startswith('col_attrs/'):
                                  n = f['matrix'].shape[1]
                              else:
                                  n = f['matrix'].shape[1]
                              if target in f:
                                  del f[target]
                              f.create_dataset(target, data=np.array([value] * n, dtype=h5py.special_dtype(vlen=str)))
                              file_results[key] = {'status': 'ok'}

                          elif kind == 'set_global_attr':
                              attr_name = op['attr_name']
                              value = op['value']
                              as_int = op.get('dtype') == 'int'
                              if as_int:
                                  value = np.int64(int(value))
                              f.attrs[attr_name] = value
                              attrs_path = 'attrs/' + attr_name
                              if attrs_path in f:
                                  del f[attrs_path]
                              if as_int:
                                  f.create_dataset(attrs_path, data=value)
                              else:
                                  f.create_dataset(attrs_path, data=np.array([value], dtype=h5py.special_dtype(vlen=str)))
                              file_results[key] = {'status': 'ok'}

                          elif kind == 'set_where':
                              ok, info = set_where(f, op)
                              file_results[key] = {'status': 'ok', 'n_changed': info} if ok else {'status': 'error', 'reason': info}

                          else:
                              file_results[key] = {'status': 'error', 'reason': 'unknown op: ' + kind}

                      except Exception as e:
                          file_results[key] = {'status': 'error', 'reason': str(e)}

          except Exception as e:
              file_results['_error'] = {'status': 'error', 'reason': str(e)}

          all_results[loom_path] = file_results

      print(json.dumps(all_results))
    PYTHON

    container = ENV.fetch('ASAP_RUN_CONTAINER')
    cmd_parts = ['docker', 'exec', '-i', container, 'python3', '-', payload_b64]

    total_ops = file_ops.values.sum(&:size)
    Rails.logger.info("[Compliance Fix] Multi-file batch: #{file_ops.size} files, #{total_ops} total ops")

    begin
      stdout, stderr, status = Open3.capture3(*cmd_parts, stdin_data: python_script)

      unless status.success?
        Rails.logger.error("[Compliance Fix] Multi-file batch Python failed: #{stderr}")
        return nil
      end

      results = JSON.parse(stdout.strip)
      # Convert inner keys to integers
      results.transform_values! { |file_res| file_res.transform_keys { |k| k == '_error' ? k : k.to_i } }
      results
    rescue JSON::ParserError => e
      Rails.logger.error("[Compliance Fix] Multi-file batch parse error: #{e.message}")
      nil
    rescue StandardError => e
      Rails.logger.error("[Compliance Fix] Multi-file batch execution error: #{e.message}")
      nil
    end
  end

  # Record compliance mappings for tracking how scFAIR metadata vectors were generated.
  # Each applied fix is recorded with its action type, source, and resolve map.
  def record_compliance_mappings(project, applied, fixes)
    now = Time.current

    # Identify which field_group (and its OntologyTermType PK) each applied field_path belongs to
    field_group_map = {}
    ott_id_map = {}
    load_field_groups.each do |fg|
      if fg[:term_path]
        field_group_map[fg[:term_path]] = fg[:id]
        ott_id_map[fg[:term_path]] = fg[:ontology_term_type_id]
      end
      if fg[:label_path]
        field_group_map[fg[:label_path]] = fg[:id]
        ott_id_map[fg[:label_path]] = fg[:ontology_term_type_id]
      end
    end

    # Pre-load source Annots in one batch query
    source_paths = applied.filter_map { |e| e[:source] || fixes[e[:field]]&.dig(:source).to_s.presence }.uniq
    source_annots = source_paths.any? ? Annot.where(project_id: project.id, name: source_paths).index_by(&:name) : {}

    # Pre-collect all replacement identifiers and names across all resolve maps
    # so we can batch-query CellOntologyTerm once instead of per-term.
    all_identifiers = Set.new
    all_names = Set.new
    applied.each do |entry|
      fix_data = fixes[entry[:field]] || {}
      next unless entry[:action] == 'resolve_paired' && fix_data[:resolve_map].present?
      is_term_id_path = entry[:field].include?('ontology_term_id')
      resolve_map = JSON.parse(fix_data[:resolve_map]) rescue next
      resolve_map.each_value do |replacement_value|
        parts = Scfair::Rules.multi_value?(replacement_value) ? Scfair::Rules.split_multi_value(replacement_value) : [replacement_value]
        parts.each { |p| is_term_id_path ? all_identifiers.add(p) : all_names.add(p) }
      end
    end

    # Batch queries: 1 for identifiers, 1 for names (instead of N individual queries)
    cot_by_identifier = all_identifiers.any? ?
      CellOntologyTerm.where(original: true, identifier: all_identifiers.to_a).index_by(&:identifier) : {}
    cot_by_name = {}
    if all_names.any?
      lower_map = all_names.each_with_object({}) { |n, h| h[n.downcase] = n }
      CellOntologyTerm.where(original: true).where('LOWER(cell_ontology_terms.name) IN (?)', lower_map.keys)
        .each { |cot| orig = lower_map[cot.name.downcase]; cot_by_name[orig] = cot if orig && !cot_by_name.key?(orig) }
    end

    applied.each do |entry|
      field_path = entry[:field]
      field_group_id = field_group_map[field_path]
      next unless field_group_id

      fix_data = fixes[field_path] || {}
      action_type = entry[:action]
      action_type = 'map_from' if action_type == 'mapped'

      source_path = entry[:source] || fix_data[:source].to_s
      source_annot = source_annots[source_path]

      mapping = ComplianceMapping.create!(
        project_id: project.id,
        compliance_schema_id: project.compliance_schemas.first&.id,
        field_group_id: field_group_id,
        ontology_term_type_id: ott_id_map[field_path],
        target_path: field_path,
        action_type: action_type,
        source_annot_id: source_annot&.id,
        source_path: source_path.presence,
        set_value: entry[:value],
        resolve_map_json: fix_data[:resolve_map].to_s.presence,
        applied_at: now
      )

      # Record individual term replacements from the resolve map
      if action_type == 'resolve_paired' && fix_data[:resolve_map].present?
        resolve_map = begin
          JSON.parse(fix_data[:resolve_map])
        rescue JSON::ParserError
          {}
        end

        is_term_id_path = field_path.include?('ontology_term_id')

        replacements_to_insert = []
        resolve_map.each do |original_value, replacement_value|
          replacement_parts = Scfair::Rules.multi_value?(replacement_value) ? Scfair::Rules.split_multi_value(replacement_value) : [replacement_value]

          replacement_parts.each do |part|
            cot = is_term_id_path ? cot_by_identifier[part] : cot_by_name[part]

            replacements_to_insert << {
              compliance_mapping_id: mapping.id,
              original_value: original_value,
              replacement_identifier: cot&.identifier || (is_term_id_path ? part : nil),
              replacement_name: cot&.name || (is_term_id_path ? nil : part),
              cell_ontology_term_id: cot&.id
            }
          end
        end

        # Bulk insert all replacements for this mapping
        ComplianceTermReplacement.insert_all!(replacements_to_insert) if replacements_to_insert.any?
      end
    rescue StandardError => e
      Rails.logger.error("[Compliance Mapping] Error recording mapping for #{entry[:field]}: #{e.message}")
    end
  end

  # Ensure an Annot record exists for a metadata field.
  # Always sets dim and data_type_id so the record is usable across the app.
  def ensure_annot_record(project, field_path, loom_path)
    relative_path = loom_path.sub(%r{\A.*/#{project.user_id}/#{project.key}/}, '')
    existing = project.annots.find_by(name: field_path, filepath: relative_path)
    return existing if existing

    dim = if field_path.start_with?('/col_attrs/')
            1
          elsif field_path.start_with?('/row_attrs/')
            2
          else
            4
          end
    data_type_id = (dim == 4) ? (DataType.find_by(name: 'STRING')&.id || 2) : (DataType.find_by(name: 'DISCRETE')&.id || 3)

    project.annots.create(
      name: field_path,
      filepath: relative_path,
      label: field_path.split('/').last,
      dim: dim,
      data_type_id: data_type_id,
      nber_cols: project.nber_cols,
      user_id: project.user_id
    )
  rescue StandardError => e
    Rails.logger.error("[Compliance Fix] Could not create Annot record: #{e.message}")
  end
end
