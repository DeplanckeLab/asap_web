# frozen_string_literal: true

# The project-side bookkeeping of a compliance fix written to a project's loom files: the loom files a fix applies to,
# and the Annot records and run / project JSON references of a rewritten metadata field (previous Annot archived as
# .bkp.N, new Annot at the canonical name). Shared by ComplianceController (fixes applied in the request) and
# ComplianceComputedFixJob (feature_is_filtered computed from the matrices in the background).
module ComplianceFixAnnotChanges
  private

  def find_project_loom_files(project)
    loom_files = []

    # Use Fo records to find LOOM files that belong to this project.
    # This avoids picking up source files (input.loom, fus/ uploads)
    # that must not be modified by compliance fixes.
    user_data_dir = ENV.fetch('USER_DATA_DIR', '/data/asap2/projects')
    project_dir = File.join(user_data_dir, project.user_id.to_s, project.key)

    Fo.where(project_id: project.id, ext: 'loom').pluck(:filepath).each do |rel_path|
      full_path = File.join(project_dir, rel_path)
      loom_files << full_path if File.exist?(full_path)
    end

    loom_files.uniq
  end

  # Apply the DB-side changes for a single field after the LOOM batch has succeeded.
  # This handles Annot archiving, Run JSON updates, and new Annot creation.
  # When skip_versioning is true the existing Annot is kept as-is (the LOOM data
  # was overwritten in place without a .vX backup).
  def apply_db_changes_for_field(project, relative_path, change, field_categories = {})
    field_path = change[:field_path]
    current_annot = change[:current_annot]
    archive_path = change[:archive_path]
    next_version = change[:next_version]
    cats = field_categories[field_path]

    if change[:skip_versioning]
      # Annot not referenced by anything: data was overwritten in place.
      # Update categories from the freshly written LOOM data.
      if current_annot
        update_attrs = {}
        if cats
          update_attrs[:categories_json] = cats[:categories_json]
          update_attrs[:list_cat_json] = cats[:list_cat_json]
          update_attrs[:nber_cats] = cats[:nber_cats]
        else
          update_attrs[:categories_json] = nil
          update_attrs[:list_cat_json] = nil
          update_attrs[:nber_cats] = nil
        end
        current_annot.update!(update_attrs)
        Rails.logger.info("[Compliance Fix] Overwritten #{field_path} in place (Annot ##{current_annot.id}, no backup needed)")
      else
        # No existing Annot -- create one
        create_annot_for_field(project, relative_path, field_path, next_version, cats)
      end
      return
    end

    # Archive old Annot record and update references
    if current_annot && archive_path
      current_annot.update!(
        name: archive_path,
        label: archive_path.split('/').last,
        latest_version: false
      )
      Rails.logger.info("[Compliance Fix] Archived Annot ##{current_annot.id}: #{field_path} -> #{archive_path}")

      update_run_attrs_json(project, field_path, archive_path)
      update_run_output_json(project, field_path, archive_path)
      update_project_json_files(project, field_path, archive_path)

      ComplianceMapping.where(project_id: project.id, source_path: field_path)
                       .update_all(source_path: archive_path)
    end

    # Create new Annot record for the replacement
    create_annot_for_field(project, relative_path, field_path, next_version, cats)
  end

  # Create a new Annot record for a compliance-fixed metadata field.
  # +cats+ is an optional hash with :categories_json, :list_cat_json, :nber_cats
  # read from the LOOM file after writing.
  def create_annot_for_field(project, relative_path, field_path, version_nber, cats = nil)
    dim = if field_path.start_with?('/col_attrs/')
            1
          elsif field_path.start_with?('/row_attrs/')
            2
          else
            4
          end
    data_type_id = (dim == 4) ? (DataType.find_by(name: 'STRING')&.id || 2) : (DataType.find_by(name: 'DISCRETE')&.id || 3)

    attrs = {
      name: field_path,
      filepath: relative_path,
      label: field_path.split('/').last,
      dim: dim,
      data_type_id: data_type_id,
      nber_cols: project.nber_cols,
      version_nber: version_nber,
      latest_version: true,
      user_id: project.user_id
    }

    if cats
      attrs[:categories_json] = cats[:categories_json]
      attrs[:list_cat_json] = cats[:list_cat_json]
      attrs[:nber_cats] = cats[:nber_cats]
    end

    annot = project.annots.create!(attrs)
    Rails.logger.info("[Compliance Fix] Created Annot for #{field_path} (v#{version_nber})")
    annot
  end

  # Find runs for this project whose attrs_json contains the old annotation
  # name (stored in the output_dataset field) and replace it with new_name.
  def update_run_attrs_json(project, old_name, new_name)
    runs = Run.where(project_id: project.id)
              .where("attrs_json LIKE ?", "%#{old_name}%")

    runs.find_each do |run|
      begin
        attrs = JSON.parse(run.attrs_json)
        changed = replace_path_in_json(attrs, old_name, new_name)
        if changed
          run.update!(attrs_json: attrs.to_json)
          Rails.logger.info("[Compliance Fix] Updated attrs_json for Run ##{run.id}: #{old_name} -> #{new_name}")
        end
      rescue StandardError => e
        Rails.logger.error("[Compliance Fix] Error updating attrs_json for Run ##{run.id}: #{e.message}")
      end
    end
  end

  # Recursively replace exact string matches of old_path with new_path
  # in all values of a parsed JSON structure.  Returns true if any
  # replacement was made.
  def replace_path_in_json(obj, old_path, new_path)
    changed = false
    case obj
    when Hash
      obj.each do |k, v|
        if v.is_a?(String) && v == old_path
          obj[k] = new_path
          changed = true
        else
          changed = true if replace_path_in_json(v, old_path, new_path)
        end
      end
    when Array
      obj.each_with_index do |v, i|
        if v.is_a?(String) && v == old_path
          obj[i] = new_path
          changed = true
        else
          changed = true if replace_path_in_json(v, old_path, new_path)
        end
      end
    end
    changed
  end

  # Find runs for this project whose output_json contains the old annotation
  # name and replace all occurrences with new_name.
  def update_run_output_json(project, old_name, new_name)
    runs = Run.where(project_id: project.id)
              .where("output_json LIKE ?", "%#{old_name}%")

    runs.find_each do |run|
      begin
        raw = run.output_json
        if raw.include?(old_name)
          updated = raw.gsub(old_name, new_name)
          run.update!(output_json: updated)
          Rails.logger.info("[Compliance Fix] Updated output_json for Run ##{run.id}: #{old_name} -> #{new_name}")
        end
      rescue StandardError => e
        Rails.logger.error("[Compliance Fix] Error updating output_json for Run ##{run.id}: #{e.message}")
      end
    end
  end

  # Update on-disk JSON files in the project directory that reference the old
  # annotation path.  Three file types are handled:
  #
  # 1. output.json (in each step/run dir) -- "metadata" array where each entry
  #    has a "name" field (e.g. "/col_attrs/tissue").
  # 2. list_metadata_to_copy.json  -- { "meta": ["/col_attrs/tissue", ...] }
  # 3. list_metadata_to_copy2.json -- same structure as above
  def update_project_json_files(project, old_path, new_path)
    project_dir = File.join(
      ENV.fetch('USER_DATA_DIR', '/data/asap2/projects'),
      project.user_id.to_s,
      project.key
    )
    return unless File.directory?(project_dir)

    # -- output.json files: update "name" inside the "metadata" array --
    Dir.glob(File.join(project_dir, '**', 'output.json')).each do |json_path|
      update_metadata_name_in_json(json_path, old_path, new_path)
    end

    # -- list_metadata_to_copy*.json files: update path strings in the "meta" array --
    Dir.glob(File.join(project_dir, '**', 'list_metadata_to_copy*.json')).each do |json_path|
      update_meta_list_in_json(json_path, old_path, new_path)
    end
  rescue StandardError => e
    Rails.logger.error("[Compliance Fix] Error updating project JSON files: #{e.message}")
  end

  # Replace old_path with new_path in the "metadata" array entries of an output.json file.
  # Each entry is a hash with a "name" key holding the annotation path.
  def update_metadata_name_in_json(json_path, old_path, new_path)
    raw = File.read(json_path)
    return unless raw.include?(old_path)

    data = JSON.parse(raw)
    changed = false

    if data.is_a?(Hash) && data['metadata'].is_a?(Array)
      data['metadata'].each do |entry|
        next unless entry.is_a?(Hash) && entry['name'] == old_path
        entry['name'] = new_path
        changed = true
      end
    end

    if changed
      File.write(json_path, JSON.pretty_generate(data))
      Rails.logger.info("[Compliance Fix] Updated #{json_path}: #{old_path} -> #{new_path}")
    end
  rescue StandardError => e
    Rails.logger.error("[Compliance Fix] Error updating #{json_path}: #{e.message}")
  end

  # Replace old_path with new_path in the "meta" array of a list_metadata_to_copy*.json file.
  # The array contains bare path strings (e.g. "/col_attrs/tissue").
  def update_meta_list_in_json(json_path, old_path, new_path)
    raw = File.read(json_path)
    return unless raw.include?(old_path)

    data = JSON.parse(raw)
    changed = false

    if data.is_a?(Hash) && data['meta'].is_a?(Array)
      data['meta'] = data['meta'].map do |entry|
        if entry == old_path
          changed = true
          new_path
        else
          entry
        end
      end
    end

    if changed
      File.write(json_path, JSON.generate(data))
      Rails.logger.info("[Compliance Fix] Updated #{json_path}: #{old_path} -> #{new_path}")
    end
  rescue StandardError => e
    Rails.logger.error("[Compliance Fix] Error updating #{json_path}: #{e.message}")
  end
end
