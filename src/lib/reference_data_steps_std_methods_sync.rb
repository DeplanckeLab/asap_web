# frozen_string_literal: true

require "json"
require "set"

# Applies Step, StdMethod, Version, DockerImage, DockerBuild, NewsItem,
# CellOntology, OntologyTermType, UploadType, ProjectType, ComplianceSchema,
# Status, ToolType, and Tool rows from a JSON snapshot produced by
# ReferenceDataCompare / bin/rake reference_data:export, or built in-memory by
# the rake tasks.
#
# Preferred entry point: +reference_data:steps_std_methods:sync_from_dev+, which
# sets +max_version_id+ and matches Step, StdMethod, Version, NewsItem,
# CellOntology, OntologyTermType, UploadType, ProjectType, ComplianceSchema,
# Status, ToolType, and Tool by primary key id (required when the same
# step name exists across pipeline versions).
#
# OBSOLETE: calling without +max_version_id+ (rake +reference_data:steps_std_methods:sync+)
# matches Step by +name+ only. That mode cannot sync a full multi-version snapshot
# and should not be used for day-to-day dev -> production.
#
# DockerImage is matched by name+tag (and by id when max_version_id is set).
# DockerBuild is matched by digest only (never force source ids; they diverge across envs).
# Foreign keys +docker_image_id+, +version_id+, +speed_id+ are remapped for the
# target database using snapshot side tables when ids differ.
# Version rows (env_json, tools_json, docker_json, activated, ...) are applied by id
# when present in the snapshot.
# NewsItem rows are applied by id when present; +user_id+ is always cleared so
# author FKs do not break across environments. In id-based mode, target-only news
# rows are removed so production matches the snapshot set.
# CellOntology and OntologyTermType rows are applied by id when present.
# In id-based mode, target-only CellOntology rows are removed (after clearing
# join rows and cell_ontology_terms) so production matches the snapshot set.
# OntologyTermType is applied after CellOntology so +cell_ontology_ids+ stay valid
# (create / update only; no OntologyTermType deletes — clas / mappings FKs).
# UploadType rows are applied by id when present (create / update only; no deletes — Fu.upload_type refs).
# ProjectType rows are applied by id when present (create / update only; no deletes — Project.project_type_id FKs).
# ComplianceSchema rows are applied by id when present (create / update only; no
# deletes — ComplianceValidation / ComplianceMapping FKs).
# Status rows are applied by id when present (create / update only; no deletes — Run/Project status_id FKs).
# ToolType is applied before Tool (create / update only; no deletes — Tool.tool_type_id FKs).
# Tool rows are applied by id when present (create / update only; no deletes).
# AnnotationStatus is intentionally not synced: it is per-project runtime data.
class ReferenceDataStepsStdMethodsSync
  SyncError = Class.new(StandardError)

  JSON_TEXT_COLUMNS = {
    "Step" => %w[
      attrs_json command_json dashboard_card_json method_attrs_json
      output_json show_view_json
    ],
    "StdMethod" => %w[
      attr_layout_json attrs_json command_json obj_attrs_json output_json
    ],
    "Version" => %w[env_json tools_json docker_json],
    "DockerImage" => %w[tools_json tool_versions_json metadata_json]
  }.freeze

  TIMESTAMP_COLUMNS = %w[created_at updated_at activated_at published_at started_at ended_at].freeze
  BOOLEAN_COLUMNS = %w[activated beta hidden obsolete published show_on_welcome multi_value active].freeze

  def initialize(snapshot_path:, dry_run: false, verbose: false, max_version_id: nil)
    @snapshot_path = snapshot_path
    @dry_run = dry_run
    @verbose = verbose
    @max_version_id = max_version_id
    @snapshot = nil
  end

  def run
    if @max_version_id.nil?
      warn "[OBSOLETE] ReferenceDataStepsStdMethodsSync name-based mode (no max_version_id). " \
           "Prefer sync_from_dev / pass max_version_id for id-based matching."
    end

    @snapshot = load_snapshot!(@snapshot_path)
    versions_in = filter_legacy_version_ids!(fetch_optional_records!("Version"))
    steps_in = filter_legacy_version!(fetch_records!("Step"))
    methods_in = filter_legacy_version!(fetch_records!("StdMethod"))
    docker_images_in = fetch_optional_records!("DockerImage")
    docker_builds_in = fetch_optional_records!("DockerBuild")
    news_items_in = fetch_optional_records_if_present!("NewsItem")
    cell_ontologies_in = fetch_optional_records_if_present!("CellOntology")
    ontology_term_types_in = fetch_optional_records_if_present!("OntologyTermType")
    upload_types_in = fetch_optional_records_if_present!("UploadType")
    project_types_in = fetch_optional_records_if_present!("ProjectType")
    compliance_schemas_in = fetch_optional_records_if_present!("ComplianceSchema")
    statuses_in = fetch_optional_records_if_present!("Status")
    tool_types_in = fetch_optional_records_if_present!("ToolType")
    tools_in = fetch_optional_records_if_present!("Tool")

    docker_by_src_id = index_optional_model!("DockerImage")
    version_by_src_id = index_optional_model!("Version")
    speed_by_src_id = index_optional_model!("Speed")

    version_remap = build_version_remap(steps_in + methods_in, version_by_src_id)
    speed_remap = build_speed_remap(methods_in, speed_by_src_id)

    assert_unique_steps!(steps_in)
    assert_unique_std_methods!(methods_in)
    snapshot_step_id_lookup = build_step_id_lookup(steps_in)

    summary = {
      docker_images_created: 0,
      docker_images_updated: 0,
      docker_images_unchanged: 0,
      docker_builds_created: 0,
      docker_builds_created_tags: [],
      # [{ name:, major:, from:, to: }] when a synced DockerImage changes its runtime_tag pin
      # (dev -> prod promotion of a patch build; see DockerImage.runtime_ref).
      docker_image_runtime_tag_changes: [],
      docker_builds_updated: 0,
      docker_builds_unchanged: 0,
      versions_created: 0,
      versions_updated: 0,
      versions_unchanged: 0,
      news_items_created: 0,
      news_items_updated: 0,
      news_items_unchanged: 0,
      news_items_deleted: 0,
      cell_ontologies_created: 0,
      cell_ontologies_updated: 0,
      cell_ontologies_unchanged: 0,
      cell_ontologies_deleted: 0,
      ontology_term_types_created: 0,
      ontology_term_types_updated: 0,
      ontology_term_types_unchanged: 0,
      upload_types_created: 0,
      upload_types_updated: 0,
      upload_types_unchanged: 0,
      project_types_created: 0,
      project_types_updated: 0,
      project_types_unchanged: 0,
      compliance_schemas_created: 0,
      compliance_schemas_updated: 0,
      compliance_schemas_unchanged: 0,
      statuses_created: 0,
      statuses_updated: 0,
      statuses_unchanged: 0,
      tool_types_created: 0,
      tool_types_updated: 0,
      tool_types_unchanged: 0,
      tools_created: 0,
      tools_updated: 0,
      tools_unchanged: 0,
      steps_created: 0,
      steps_updated: 0,
      steps_unchanged: 0,
      std_methods_created: 0,
      std_methods_updated: 0,
      std_methods_unchanged: 0,
      dry_run: @dry_run
    }

    ActiveRecord::Base.transaction(requires_new: true) do
      apply_docker_images!(docker_images_in, summary)
      docker_remap = build_docker_image_remap(
        steps_in + methods_in + docker_builds_in,
        docker_by_src_id
      )
      apply_docker_builds!(docker_builds_in, docker_remap, summary)
      apply_versions!(versions_in, summary)
      apply_news_items!(news_items_in, summary)
      apply_cell_ontologies!(cell_ontologies_in, summary)
      apply_ontology_term_types!(ontology_term_types_in, summary)
      apply_upload_types!(upload_types_in, summary)
      apply_project_types!(project_types_in, summary)
      apply_compliance_schemas!(compliance_schemas_in, summary)
      apply_statuses!(statuses_in, summary)
      apply_tool_types!(tool_types_in, summary)
      apply_tools!(tools_in, summary)
      apply_steps!(steps_in, docker_remap, version_remap, summary)
      apply_std_methods!(
        steps_in,
        methods_in,
        snapshot_step_id_lookup,
        docker_remap,
        version_remap,
        speed_remap,
        summary
      )

      raise ActiveRecord::Rollback if @dry_run
    end

    print_summary(
      summary,
      versions_in,
      steps_in,
      docker_images_in,
      docker_builds_in,
      news_items_in,
      cell_ontologies_in,
      ontology_term_types_in,
      upload_types_in,
      project_types_in,
      compliance_schemas_in,
      statuses_in,
      tool_types_in,
      tools_in,
      methods_in
    )
    summary
  end

  private

  def match_by_version?
    !@max_version_id.nil?
  end

  def match_by_id?
    match_by_version?
  end

  def filter_legacy_version!(rows)
    return rows if @max_version_id.nil?

    rows.select do |row|
      vid = row["version_id"]
      !vid.nil? && vid.to_i < @max_version_id
    end
  end

  def filter_legacy_version_ids!(rows)
    return rows if @max_version_id.nil?

    rows.select { |row| row["id"].to_i < @max_version_id }
  end

  def load_snapshot!(path)
    raw = File.read(path)
    JSON.parse(raw)
  rescue Errno::ENOENT
    raise SyncError, "Snapshot file not found: #{path}"
  rescue JSON::ParserError => e
    raise SyncError, "Invalid JSON in #{path}: #{e.message}"
  end

  def fetch_records!(model_name)
    list = @snapshot["records"] && @snapshot["records"][model_name]
    raise SyncError, "Snapshot missing records[#{model_name}]" if list.nil?
    raise SyncError, "records[#{model_name}] must be an array" unless list.is_a?(Array)

    list
  end

  def fetch_optional_records!(model_name)
    list = @snapshot["records"] && @snapshot["records"][model_name]
    return [] if list.nil?
    raise SyncError, "records[#{model_name}] must be an array" unless list.is_a?(Array)

    list
  end

  # Like fetch_optional_records!, but returns nil when the model key is absent so
  # callers can skip apply entirely (important for destructive syncs like NewsItem).
  def fetch_optional_records_if_present!(model_name)
    return nil unless @snapshot["records"]&.key?(model_name)

    fetch_optional_records!(model_name)
  end

  def index_optional_model!(model_name)
    list = @snapshot["records"] && @snapshot["records"][model_name]
    return {} if list.nil?

    raise SyncError, "records[#{model_name}] must be an array" unless list.is_a?(Array)

    list.each_with_object({}) do |row, h|
      id = row["id"]
      raise SyncError, "#{model_name} row without id: #{row.inspect}" if id.nil?

      h[id] = row
    end
  end

  def assert_unique_steps!(steps_in)
    seen = {}
    steps_in.each do |row|
      if match_by_id?
        key = row["id"]
        raise SyncError, "Step row without id: #{row.inspect}" if key.nil?
      else
        key = step_snapshot_key(row)
        n = row["name"].to_s
        raise SyncError, "Step row without name: #{row.inspect}" if n.empty?
      end

      seen[key] = (seen[key] || 0) + 1
    end
    dup = seen.select { |_, c| c > 1 }.keys
    return if dup.empty?

    message =
      if match_by_id?
        "Duplicate step ids in snapshot: #{dup.join(', ')}"
      elsif match_by_version?
        "Duplicate steps in snapshot (same name and version_id): #{format_step_keys(dup)}"
      else
        # Keys are step name strings (not [name, version_id] pairs).
        "Duplicate step names in snapshot (cannot sync by name alone; " \
          "same name exists across versions — use sync_from_dev / MAX_VERSION_ID path): " \
          "#{dup.join(', ')}"
      end
    raise SyncError, message
  end

  def assert_unique_std_methods!(methods_in)
    seen = {}
    methods_in.each do |row|
      if match_by_id?
        key = row["id"]
        raise SyncError, "StdMethod row without id: #{row.inspect}" if key.nil?
      else
        sid = row["step_id"]
        n = row["name"].to_s
        raise SyncError, "StdMethod row without name (step_id=#{sid}): #{row.inspect}" if n.empty?
        raise SyncError, "StdMethod row without step_id: #{row.inspect}" if sid.nil?

        key = [sid, n]
      end
      seen[key] = (seen[key] || 0) + 1
    end
    dup = seen.select { |_, c| c > 1 }.keys
    return if dup.empty?

    message =
      if match_by_id?
        "Duplicate std_method ids in snapshot: #{dup.join(', ')}"
      else
        "Duplicate std_methods in snapshot (same step_id and name): #{dup.map { |sid, n| "step_id=#{sid} name=#{n.inspect}" }.join(', ')}"
      end
    raise SyncError, message
  end

  def step_snapshot_key(row)
    name = row["name"].to_s
    return name unless match_by_version?

    vid = row["version_id"]
    raise SyncError, "Step #{name.inspect} missing version_id (required for legacy sync)" if vid.nil?

    [name, vid]
  end

  def format_step_keys(keys)
    keys.map do |key|
      match_by_version? ? "name=#{key[0].inspect} version_id=#{key[1]}" : key.inspect
    end.join(", ")
  end

  def build_step_id_lookup(steps_in)
    steps_in.each_with_object({}) do |row, h|
      h[row["id"]] = { "name" => row["name"].to_s, "version_id" => row["version_id"] }
    end
  end

  def snapshot_step_keys_set(steps_in, version_remap)
    steps_in.map do |row|
      vid = row["version_id"]
      mapped_vid = version_remap[vid] || vid
      match_by_version? ? [row["name"].to_s, mapped_vid] : row["name"].to_s
    end.to_set
  end

  def collect_docker_image_ids(rows)
    rows.map { |r| r["docker_image_id"] }.compact.uniq
  end

  def collect_version_ids(rows)
    rows.map { |r| r["version_id"] }.compact.uniq
  end

  def collect_speed_ids(rows)
    rows.map { |r| r["speed_id"] }.compact.uniq
  end

  def build_docker_image_remap(all_rows, docker_by_src_id)
    remap = {}
    collect_docker_image_ids(all_rows).each do |src_id|
      src = docker_by_src_id[src_id]
      if src.nil?
        raise SyncError,
              "docker_image_id #{src_id} referenced but DockerImage id #{src_id} is missing from snapshot. " \
              "Export with MODELS=Step,StdMethod,DockerImage,DockerBuild,Version,Speed (include DockerImage)."
      end

      dst = DockerImage.find_by(name: src["name"].to_s, tag: src["tag"].to_s)
      if dst.nil? && match_by_id?
        dst = DockerImage.find_by(id: src_id)
      end
      unless dst
        # apply_docker_images! already ran; dry-run skips creates so use a provisional id.
        if @dry_run
          remap[src_id] = src_id
          next
        end

        raise SyncError,
              "No target DockerImage for snapshot id #{src_id} name=#{src['name'].inspect} tag=#{src['tag'].inspect}"
      end

      remap[src_id] = dst.id
    end
    remap
  end

  def build_version_remap(all_rows, version_by_src_id)
    remap = {}
    collect_version_ids(all_rows).each do |src_id|
      remap[src_id] = resolve_version_id!(src_id, version_by_src_id)
    end
    remap
  end

  def resolve_version_id!(source_id, version_by_src_id)
    return source_id if Version.exists?(id: source_id)

    src = version_by_src_id[source_id]
    if src.nil?
      raise SyncError,
            "version_id #{source_id} is not present on target and snapshot has no Version row for it. " \
            "Export with MODELS=...,Version or align Version primary keys."
    end

    by_desc = Version.where(description: src["description"]).load
    return by_desc.first.id if by_desc.one?

    by_rel = Version.where(release_date: src["release_date"], beta: src["beta"]).load
    return by_rel.first.id if by_rel.one?

    raise SyncError,
          "Cannot map snapshot version id #{source_id} to target (description and release_date+beta not unique)"
  end

  def build_speed_remap(std_methods_in, speed_by_src_id)
    remap = {}
    collect_speed_ids(std_methods_in).each do |src_id|
      remap[src_id] = resolve_speed_id!(src_id, speed_by_src_id)
    end
    remap
  end

  def resolve_speed_id!(source_id, speed_by_src_id)
    return source_id if Speed.exists?(id: source_id)

    src = speed_by_src_id[source_id]
    if src.nil?
      raise SyncError,
            "speed_id #{source_id} is not present on target and snapshot has no Speed row for it. " \
            "Export with MODELS=...,Speed or align Speed primary keys."
    end

    dst = Speed.find_by(name: src["name"].to_s)
    raise SyncError, "No target Speed named #{src['name'].inspect} for snapshot speed id #{source_id}" unless dst

    dst.id
  end

  def remap_fk(value, table)
    return nil if value.nil?

    mapped = table[value]
    raise SyncError, "Internal error: missing remap for fk value #{value}" if mapped.nil?

    mapped
  end

  def prepare_row_for_model(model_class, row, fk_maps)
    attrs = row.except("id")
    attrs["docker_image_id"] = remap_fk(attrs["docker_image_id"], fk_maps[:docker]) if fk_maps[:docker]
    if fk_maps[:version] && attrs.key?("version_id")
      attrs["version_id"] = remap_fk(attrs["version_id"], fk_maps[:version])
    end
    if model_class == StdMethod && fk_maps[:speed] && attrs.key?("speed_id") && !attrs["speed_id"].nil?
      attrs["speed_id"] = remap_fk(attrs["speed_id"], fk_maps[:speed])
    end
    encode_json_columns!(model_class.name, attrs)
    attrs
  end

  def prepare_version_row(row)
    attrs = row.except("id")
    encode_json_columns!("Version", attrs)
    attrs
  end

  def prepare_docker_image_row(row)
    attrs = row.except("id")
    encode_json_columns!("DockerImage", attrs)
    attrs
  end

  def prepare_news_item_row(row)
    attrs = row.except("id")
    # Authors differ across environments; avoid FK failures on production users.
    attrs["user_id"] = nil
    # Dev may be ahead of prod schema (e.g. github_discussion_* columns).
    # Only apply attributes the target table actually has.
    target_columns = NewsItem.column_names.to_set
    attrs.select { |column, _value| target_columns.include?(column) }
  end

  # Columns that describe the terms loaded in this database (set by rake load_ontologies /
  # extract_ids_from_ontologies), not the ontology's configuration: never copied from the source,
  # otherwise the target's stale terms pass for parsed with the current parser and are not reloaded.
  CELL_ONTOLOGY_LOCAL_STATE_COLUMNS = %w[obo_format_version isa_lineage_version].freeze

  def prepare_cell_ontology_row(row)
    attrs = row.except("id", *CELL_ONTOLOGY_LOCAL_STATE_COLUMNS)
    target_columns = CellOntology.column_names.to_set
    attrs.select { |column, _value| target_columns.include?(column) }
  end

  def prepare_ontology_term_type_row(row)
    attrs = row.except("id")
    target_columns = OntologyTermType.column_names.to_set
    attrs.select { |column, _value| target_columns.include?(column) }
  end

  def prepare_upload_type_row(row)
    attrs = row.except("id")
    target_columns = UploadType.column_names.to_set
    attrs.select { |column, _value| target_columns.include?(column) }
  end

  def prepare_project_type_row(row)
    attrs = row.except("id")
    target_columns = ProjectType.column_names.to_set
    attrs.select { |column, _value| target_columns.include?(column) }
  end

  def prepare_compliance_schema_row(row)
    attrs = row.except("id")
    target_columns = ComplianceSchema.column_names.to_set
    attrs.select { |column, _value| target_columns.include?(column) }
  end

  def prepare_status_row(row)
    attrs = row.except("id")
    target_columns = Status.column_names.to_set
    attrs.select { |column, _value| target_columns.include?(column) }
  end

  def prepare_tool_type_row(row)
    attrs = row.except("id")
    target_columns = ToolType.column_names.to_set
    attrs.select { |column, _value| target_columns.include?(column) }
  end

  def prepare_tool_row(row)
    attrs = row.except("id")
    target_columns = Tool.column_names.to_set
    attrs.select { |column, _value| target_columns.include?(column) }
  end

  def prepare_docker_build_row(row, docker_remap)
    attrs = row.except("id")
    src_docker_image_id = attrs["docker_image_id"]
    raise SyncError, "DockerBuild row without docker_image_id: #{row.inspect}" if src_docker_image_id.nil?

    attrs["docker_image_id"] = remap_fk(src_docker_image_id, docker_remap)
    attrs
  end

  def apply_docker_images!(docker_images_in, summary)
    return if docker_images_in.empty?

    docker_images_in.sort_by { |row| row["id"].to_i }.each do |src|
      src_id = src["id"]
      raise SyncError, "DockerImage row without id: #{src.inspect}" if src_id.nil?

      name = src["name"].to_s
      tag = src["tag"].to_s
      raise SyncError, "DockerImage id=#{src_id} missing name or tag" if name.empty? || tag.empty?

      prepared = prepare_docker_image_row(src)
      label = "id=#{src_id} name=#{name.inspect} tag=#{tag.inspect}"
      record = DockerImage.find_by(name: name, tag: tag)
      record = DockerImage.find_by(id: src_id) if record.nil? && match_by_id?

      if record.nil?
        log_change(:create, "DockerImage #{label}")
        summary[:docker_images_created] += 1
        note_runtime_tag_change!(summary, name, tag, nil, prepared["runtime_tag"])
        next if @dry_run

        if match_by_id?
          DockerImage.create!(prepared.merge("id" => src_id))
        else
          DockerImage.create!(prepared)
        end
        next
      end

      if record_attributes_match?(record, prepared)
        summary[:docker_images_unchanged] += 1
        next
      end

      log_change(:update, "DockerImage #{label} (target id=#{record.id})")
      log_verbose_diff!(record, prepared)
      summary[:docker_images_updated] += 1
      if prepared.key?("runtime_tag")
        note_runtime_tag_change!(summary, name, tag, record.runtime_tag, prepared["runtime_tag"])
      end
      next if @dry_run

      record.update!(prepared)
    end
  end

  def note_runtime_tag_change!(summary, name, major, from, to)
    from = from.to_s.presence
    to = to.to_s.presence
    return if from == to

    summary[:docker_image_runtime_tag_changes] << { name: name, major: major, from: from, to: to }
    log_change(:update, "DockerImage #{name}:#{major} runtime_tag #{from || '(none)'} -> #{to || '(none)'}")
  end

  def apply_docker_builds!(docker_builds_in, docker_remap, summary)
    return if docker_builds_in.empty?

    docker_builds_in.sort_by { |row| row["id"].to_i }.each do |src|
      src_id = src["id"]
      digest = src["digest"].to_s
      raise SyncError, "DockerBuild row without digest: #{src.inspect}" if digest.empty?

      prepared = prepare_docker_build_row(src, docker_remap)
      label = "id=#{src_id} tag=#{prepared['tag'].inspect} digest=#{digest}"
      # Content-addressable by digest:
      # - never force source primary keys (ids diverge across environments)
      # - never rewrite digest on an existing row (identity key)
      # - unknown digests are inserted as new rows; prod-only digests are left alone
      record = DockerBuild.find_by(digest: digest)

      if record.nil?
        log_change(:create, "DockerBuild #{label}")
        summary[:docker_builds_created] += 1
        summary[:docker_builds_created_tags] << prepared["tag"].to_s
        next if @dry_run

        DockerBuild.create!(prepared.except("id"))
        next
      end

      # Digest matched: only non-identity fields may change (tag, docker_image_id, ...).
      comparable = prepared.except("created_at", "id", "digest")
      if record_attributes_match?(record, comparable)
        summary[:docker_builds_unchanged] += 1
        next
      end

      log_change(:update, "DockerBuild #{label} (target id=#{record.id})")
      log_verbose_diff!(record, comparable)
      summary[:docker_builds_updated] += 1
      next if @dry_run

      record.update!(comparable)
    end
  end

  def apply_versions!(versions_in, summary)
    return if versions_in.empty?

    versions_in.sort_by { |row| row["id"].to_i }.each do |src|
      src_id = src["id"]
      raise SyncError, "Version row without id: #{src.inspect}" if src_id.nil?

      prepared = prepare_version_row(src)
      record = Version.find_by(id: src_id)

      if record.nil?
        log_change(:create, "Version id=#{src_id}")
        summary[:versions_created] += 1
        next if @dry_run

        Version.create!(prepared.merge("id" => src_id))
        next
      end

      if record_attributes_match?(record, prepared)
        summary[:versions_unchanged] += 1
        next
      end

      log_change(:update, "Version id=#{src_id}")
      log_verbose_diff!(record, prepared)
      summary[:versions_updated] += 1
      next if @dry_run

      record.update!(prepared)
    end
  end

  def apply_news_items!(news_items_in, summary)
    return if news_items_in.nil?

    unless ActiveRecord::Base.connection.table_exists?(:news_items)
      raise SyncError,
            "news_items table is missing on the target database. " \
            "Run migrations (CreateNewsItems) before syncing NewsItem rows."
    end

    source_ids = news_items_in.map { |row| row["id"].to_i }.to_set

    news_items_in.sort_by { |row| row["id"].to_i }.each do |src|
      src_id = src["id"]
      raise SyncError, "NewsItem row without id: #{src.inspect}" if src_id.nil?

      prepared = prepare_news_item_row(src)
      title = prepared["title"].to_s
      label = "id=#{src_id} title=#{title.inspect}"
      record = NewsItem.find_by(id: src_id)

      if record.nil?
        log_change(:create, "NewsItem #{label}")
        summary[:news_items_created] += 1
        next if @dry_run

        NewsItem.create!(prepared.merge("id" => src_id))
        next
      end

      if record_attributes_match?(record, prepared)
        summary[:news_items_unchanged] += 1
        next
      end

      log_change(:update, "NewsItem #{label} (target id=#{record.id})")
      log_verbose_diff!(record, prepared)
      summary[:news_items_updated] += 1
      next if @dry_run

      record.update!(prepared)
    end

    return unless match_by_id?

    NewsItem.order(:id).each do |record|
      next if source_ids.include?(record.id)

      log_change(:delete, "NewsItem id=#{record.id} title=#{record.title.inspect}")
      summary[:news_items_deleted] += 1
      next if @dry_run

      record.destroy!
    end

    return if @dry_run || news_items_in.empty?

    reset_pk_sequence!("news_items")
  end

  def apply_cell_ontologies!(cell_ontologies_in, summary)
    return if cell_ontologies_in.nil?

    unless ActiveRecord::Base.connection.table_exists?(:cell_ontologies)
      raise SyncError,
            "cell_ontologies table is missing on the target database. " \
            "Run migrations before syncing CellOntology rows."
    end

    source_ids = cell_ontologies_in.map { |row| row["id"].to_i }.to_set

    cell_ontologies_in.sort_by { |row| row["id"].to_i }.each do |src|
      src_id = src["id"]
      raise SyncError, "CellOntology row without id: #{src.inspect}" if src_id.nil?

      prepared = prepare_cell_ontology_row(src)
      name = prepared["name"].to_s
      tag = prepared["tag"].to_s
      label = "id=#{src_id} name=#{name.inspect} tag=#{tag.inspect}"
      record = CellOntology.find_by(id: src_id)

      if record.nil?
        log_change(:create, "CellOntology #{label}")
        summary[:cell_ontologies_created] += 1
        next if @dry_run

        CellOntology.create!(prepared.merge("id" => src_id))
        next
      end

      if record_attributes_match?(record, prepared)
        summary[:cell_ontologies_unchanged] += 1
        next
      end

      log_change(:update, "CellOntology #{label} (target id=#{record.id})")
      log_verbose_diff!(record, prepared)
      summary[:cell_ontologies_updated] += 1
      next if @dry_run

      record.update!(prepared)
    end

    if match_by_id?
      CellOntology.order(:id).each do |record|
        next if source_ids.include?(record.id)

        term_count = CellOntologyTerm.where(cell_ontology_id: record.id).count
        log_change(
          :delete,
          "CellOntology id=#{record.id} name=#{record.name.inspect} tag=#{record.tag.inspect}" \
          "#{term_count.positive? ? " (and #{term_count} cell_ontology_terms)" : ''}"
        )
        summary[:cell_ontologies_deleted] += 1
        next if @dry_run

        destroy_synced_cell_ontology!(record)
      end
    end

    return if @dry_run || (cell_ontologies_in.empty? && summary[:cell_ontologies_deleted].to_i.zero?)

    reset_pk_sequence!("cell_ontologies")
  end

  # CellOntology has dependent: :restrict_with_exception on terms, and a HABTM
  # join table. Clear both before destroy so target-only rows can be removed.
  def destroy_synced_cell_ontology!(record)
    CellOntologyTerm.where(cell_ontology_id: record.id).delete_all
    if ActiveRecord::Base.connection.table_exists?(:cell_ontologies_organisms)
      ActiveRecord::Base.connection.exec_delete(
        "DELETE FROM cell_ontologies_organisms WHERE cell_ontology_id = #{Integer(record.id)}",
        "SQL"
      )
    end
    record.destroy!
  end

  def apply_ontology_term_types!(ontology_term_types_in, summary)
    return if ontology_term_types_in.nil?

    unless ActiveRecord::Base.connection.table_exists?(:ontology_term_types)
      raise SyncError,
            "ontology_term_types table is missing on the target database. " \
            "Run migrations before syncing OntologyTermType rows."
    end

    ontology_term_types_in.sort_by { |row| row["id"].to_i }.each do |src|
      src_id = src["id"]
      raise SyncError, "OntologyTermType row without id: #{src.inspect}" if src_id.nil?

      prepared = prepare_ontology_term_type_row(src)
      name = prepared["name"].to_s
      label = "id=#{src_id} name=#{name.inspect}"
      record = OntologyTermType.find_by(id: src_id)

      if record.nil?
        log_change(:create, "OntologyTermType #{label}")
        summary[:ontology_term_types_created] += 1
        next if @dry_run

        OntologyTermType.create!(prepared.merge("id" => src_id))
        next
      end

      if record_attributes_match?(record, prepared)
        summary[:ontology_term_types_unchanged] += 1
        next
      end

      log_change(:update, "OntologyTermType #{label} (target id=#{record.id})")
      log_verbose_diff!(record, prepared)
      summary[:ontology_term_types_updated] += 1
      next if @dry_run

      record.update!(prepared)
    end

    return if @dry_run || ontology_term_types_in.empty?

    reset_pk_sequence!("ontology_term_types")
  end

  def apply_upload_types!(upload_types_in, summary)
    return if upload_types_in.nil?

    unless ActiveRecord::Base.connection.table_exists?(:upload_types)
      raise SyncError,
            "upload_types table is missing on the target database. " \
            "Run migrations before syncing UploadType rows."
    end

    upload_types_in.sort_by { |row| row["id"].to_i }.each do |src|
      src_id = src["id"]
      raise SyncError, "UploadType row without id: #{src.inspect}" if src_id.nil?

      prepared = prepare_upload_type_row(src)
      name = prepared["name"].to_s
      label = "id=#{src_id} name=#{name.inspect}"
      record = UploadType.find_by(id: src_id)

      if record.nil?
        log_change(:create, "UploadType #{label}")
        summary[:upload_types_created] += 1
        next if @dry_run

        UploadType.create!(prepared.merge("id" => src_id))
        next
      end

      if record_attributes_match?(record, prepared)
        summary[:upload_types_unchanged] += 1
        next
      end

      log_change(:update, "UploadType #{label} (target id=#{record.id})")
      log_verbose_diff!(record, prepared)
      summary[:upload_types_updated] += 1
      next if @dry_run

      record.update!(prepared)
    end

    return if @dry_run || upload_types_in.empty?

    reset_pk_sequence!("upload_types")
  end

  def apply_project_types!(project_types_in, summary)
    return if project_types_in.nil?

    unless ActiveRecord::Base.connection.table_exists?(:project_types)
      raise SyncError,
            "project_types table is missing on the target database. " \
            "Run migrations before syncing ProjectType rows."
    end

    project_types_in.sort_by { |row| row["id"].to_i }.each do |src|
      src_id = src["id"]
      raise SyncError, "ProjectType row without id: #{src.inspect}" if src_id.nil?

      prepared = prepare_project_type_row(src)
      tag = prepared["tag"].to_s
      label = "id=#{src_id} tag=#{tag.inspect}"
      record = ProjectType.find_by(id: src_id)

      if record.nil?
        log_change(:create, "ProjectType #{label}")
        summary[:project_types_created] += 1
        next if @dry_run

        ProjectType.create!(prepared.merge("id" => src_id))
        next
      end

      if record_attributes_match?(record, prepared)
        summary[:project_types_unchanged] += 1
        next
      end

      log_change(:update, "ProjectType #{label} (target id=#{record.id})")
      log_verbose_diff!(record, prepared)
      summary[:project_types_updated] += 1
      next if @dry_run

      record.update!(prepared)
    end

    return if @dry_run || project_types_in.empty?

    reset_pk_sequence!("project_types")
  end

  def apply_compliance_schemas!(compliance_schemas_in, summary)
    return if compliance_schemas_in.nil?

    unless ActiveRecord::Base.connection.table_exists?(:compliance_schemas)
      raise SyncError,
            "compliance_schemas table is missing on the target database. " \
            "Run migrations before syncing ComplianceSchema rows."
    end

    compliance_schemas_in.sort_by { |row| row["id"].to_i }.each do |src|
      src_id = src["id"]
      raise SyncError, "ComplianceSchema row without id: #{src.inspect}" if src_id.nil?

      prepared = prepare_compliance_schema_row(src)
      name = prepared["name"].to_s
      tags = prepared["project_type_tags"].to_s
      label = "id=#{src_id} name=#{name.inspect} tags=#{tags.inspect}"
      record = ComplianceSchema.find_by(id: src_id)

      if record.nil?
        log_change(:create, "ComplianceSchema #{label}")
        summary[:compliance_schemas_created] += 1
        next if @dry_run

        ComplianceSchema.create!(prepared.merge("id" => src_id))
        next
      end

      if record_attributes_match?(record, prepared)
        summary[:compliance_schemas_unchanged] += 1
        next
      end

      log_change(:update, "ComplianceSchema #{label} (target id=#{record.id})")
      log_verbose_diff!(record, prepared)
      summary[:compliance_schemas_updated] += 1
      next if @dry_run

      record.update!(prepared)
    end

    return if @dry_run || compliance_schemas_in.empty?

    reset_pk_sequence!("compliance_schemas")
  end

  def apply_statuses!(statuses_in, summary)
    return if statuses_in.nil?

    unless ActiveRecord::Base.connection.table_exists?(:statuses)
      raise SyncError,
            "statuses table is missing on the target database. " \
            "Run migrations before syncing Status rows."
    end

    statuses_in.sort_by { |row| row["id"].to_i }.each do |src|
      src_id = src["id"]
      raise SyncError, "Status row without id: #{src.inspect}" if src_id.nil?

      prepared = prepare_status_row(src)
      name = prepared["name"].to_s
      label = "id=#{src_id} name=#{name.inspect}"
      record = Status.find_by(id: src_id)

      if record.nil?
        log_change(:create, "Status #{label}")
        summary[:statuses_created] += 1
        next if @dry_run

        Status.create!(prepared.merge("id" => src_id))
        next
      end

      if record_attributes_match?(record, prepared)
        summary[:statuses_unchanged] += 1
        next
      end

      log_change(:update, "Status #{label} (target id=#{record.id})")
      log_verbose_diff!(record, prepared)
      summary[:statuses_updated] += 1
      next if @dry_run

      record.update!(prepared)
    end

    return if @dry_run || statuses_in.empty?

    reset_pk_sequence!("statuses")
  end

  def apply_tool_types!(tool_types_in, summary)
    return if tool_types_in.nil?

    unless ActiveRecord::Base.connection.table_exists?(:tool_types)
      raise SyncError,
            "tool_types table is missing on the target database. " \
            "Run migrations before syncing ToolType rows."
    end

    tool_types_in.sort_by { |row| row["id"].to_i }.each do |src|
      src_id = src["id"]
      raise SyncError, "ToolType row without id: #{src.inspect}" if src_id.nil?

      prepared = prepare_tool_type_row(src)
      name = prepared["name"].to_s
      label = "id=#{src_id} name=#{name.inspect}"
      record = ToolType.find_by(id: src_id)

      if record.nil?
        log_change(:create, "ToolType #{label}")
        summary[:tool_types_created] += 1
        next if @dry_run

        ToolType.create!(prepared.merge("id" => src_id))
        next
      end

      if record_attributes_match?(record, prepared)
        summary[:tool_types_unchanged] += 1
        next
      end

      log_change(:update, "ToolType #{label} (target id=#{record.id})")
      log_verbose_diff!(record, prepared)
      summary[:tool_types_updated] += 1
      next if @dry_run

      record.update!(prepared)
    end

    return if @dry_run || tool_types_in.empty?

    reset_pk_sequence!("tool_types")
  end

  def apply_tools!(tools_in, summary)
    return if tools_in.nil?

    unless ActiveRecord::Base.connection.table_exists?(:tools)
      raise SyncError,
            "tools table is missing on the target database. " \
            "Run migrations before syncing Tool rows."
    end

    tools_in.sort_by { |row| row["id"].to_i }.each do |src|
      src_id = src["id"]
      raise SyncError, "Tool row without id: #{src.inspect}" if src_id.nil?

      prepared = prepare_tool_row(src)
      name = prepared["name"].to_s
      package = prepared["package"].to_s
      label = "id=#{src_id} name=#{name.inspect} package=#{package.inspect}"
      record = Tool.find_by(id: src_id)

      if record.nil?
        log_change(:create, "Tool #{label}")
        summary[:tools_created] += 1
        next if @dry_run

        Tool.create!(prepared.merge("id" => src_id))
        next
      end

      if record_attributes_match?(record, prepared)
        summary[:tools_unchanged] += 1
        next
      end

      log_change(:update, "Tool #{label} (target id=#{record.id})")
      log_verbose_diff!(record, prepared)
      summary[:tools_updated] += 1
      next if @dry_run

      record.update!(prepared)
    end

    return if @dry_run || tools_in.empty?

    reset_pk_sequence!("tools")
  end

  def reset_pk_sequence!(table_name)
    quoted_table_name = ActiveRecord::Base.connection.quote(table_name)
    sql = <<~SQL.squish
      SELECT setval(
        pg_get_serial_sequence(#{quoted_table_name}, 'id'),
        COALESCE((SELECT MAX(id) FROM #{table_name}), 0) + 1,
        false
      )
    SQL
    ActiveRecord::Base.connection.execute(sql)
  end

  def encode_json_columns!(model_name, attrs)
    (JSON_TEXT_COLUMNS[model_name] || []).each do |col|
      next unless attrs.key?(col)

      v = attrs[col]
      next if v.nil?
      next if v.is_a?(String)

      attrs[col] = JSON.generate(v)
    end
  end

  def apply_steps!(steps_in, docker_remap, version_remap, summary)
    fk = { docker: docker_remap, version: version_remap }
    sort_steps = match_by_id? ? ->(r) { r["id"].to_i } : ->(r) { [r["version_id"].to_i, r["rank"].to_i, r["name"].to_s] }
    steps_in.sort_by(&sort_steps).each do |src|
      if match_by_id?
        apply_step_by_id!(src, fk, summary)
      else
        apply_step_by_name!(src, fk, summary)
      end
    end
  end

  def apply_step_by_id!(src, fk, summary)
    src_id = src["id"]
    raise SyncError, "Step row without id: #{src.inspect}" if src_id.nil?

    prepared = prepare_row_for_model(Step, src, fk)
    step_label = step_log_label(src_id, prepared["name"], prepared["version_id"])
    record = Step.find_by(id: src_id)

    if record.nil?
      log_change(:create, "Step #{step_label}")
      summary[:steps_created] += 1
      return if @dry_run

      Step.create!(prepared.merge("id" => src_id))
      return
    end

    if record_attributes_match?(record, prepared)
      summary[:steps_unchanged] += 1
      return
    end

    log_change(:update, "Step #{step_label}")
    log_verbose_diff!(record, prepared)
    summary[:steps_updated] += 1
    return if @dry_run

    record.update!(prepared)
  end

  def apply_step_by_name!(src, fk, summary)
    name = src["name"].to_s
    prepared = prepare_row_for_model(Step, src, fk)
    existing = find_target_steps(name, prepared["version_id"])
    step_label = step_log_label(nil, name, prepared["version_id"])

    if existing.size > 1
      raise SyncError, "Multiple target Step rows for #{step_label}; resolve manually before sync"
    end

    if existing.empty?
      log_change(:create, "Step #{step_label}")
      summary[:steps_created] += 1
      return if @dry_run

      Step.create!(prepared)
      return
    end

    record = existing.first
    if record_attributes_match?(record, prepared)
      summary[:steps_unchanged] += 1
      return
    end

    log_change(:update, "Step id=#{record.id} #{step_label}")
    log_verbose_diff!(record, prepared)
    summary[:steps_updated] += 1
    return if @dry_run

    record.update!(prepared)
  end

  def apply_std_methods!(steps_in, methods_in, snapshot_step_id_lookup, docker_remap, version_remap, speed_remap, summary)
    fk = { docker: docker_remap, version: version_remap, speed: speed_remap }
    snapshot_step_ids = steps_in.map { |row| row["id"].to_i }.to_set
    sort_methods =
      if match_by_id?
        ->(r) { r["id"].to_i }
      else
        lambda do |r|
          info = snapshot_step_id_lookup[r["step_id"]] || {}
          [info["name"].to_s, info["version_id"].to_i, r["name"].to_s]
        end
      end
    methods_in.sort_by(&sort_methods).each do |src|
      if match_by_id?
        apply_std_method_by_id!(src, fk, summary, snapshot_step_ids: snapshot_step_ids)
      else
        apply_std_method_by_name!(src, snapshot_step_id_lookup, steps_in, version_remap, fk, summary)
      end
    end
  end

  def apply_std_method_by_id!(src, fk, summary, snapshot_step_ids:)
    src_id = src["id"]
    step_src_id = src["step_id"]
    raise SyncError, "StdMethod row without id: #{src.inspect}" if src_id.nil?
    raise SyncError, "StdMethod id=#{src_id} row without step_id: #{src.inspect}" if step_src_id.nil?

    prepared = prepare_row_for_model(StdMethod, src, fk)
    prepared["step_id"] = step_src_id
    method_label = std_method_log_label(src_id, step_src_id, prepared["name"], prepared["version_id"])
    pending_new_step = !Step.exists?(id: step_src_id) && snapshot_step_ids.include?(step_src_id.to_i)

    if pending_new_step && @dry_run
      record = StdMethod.find_by(id: src_id)
      if record.nil?
        log_change(:create, "StdMethod #{method_label} (after new Step in same run)")
        summary[:std_methods_created] += 1
      elsif record_attributes_match?(record, prepared)
        summary[:std_methods_unchanged] += 1
      else
        log_change(:update, "StdMethod #{method_label} (after new Step in same run)")
        log_verbose_diff!(record, prepared)
        summary[:std_methods_updated] += 1
      end
      return
    end

    unless Step.exists?(id: step_src_id)
      raise SyncError,
            "StdMethod id=#{src_id} references step_id=#{step_src_id} which is missing on target " \
            "(create the Step first or align primary keys)"
    end

    record = StdMethod.find_by(id: src_id)

    if record.nil?
      log_change(:create, "StdMethod #{method_label}")
      summary[:std_methods_created] += 1
      return if @dry_run

      StdMethod.create!(prepared.merge("id" => src_id))
      return
    end

    if record_attributes_match?(record, prepared)
      summary[:std_methods_unchanged] += 1
      return
    end

    log_change(:update, "StdMethod #{method_label}")
    log_verbose_diff!(record, prepared)
    summary[:std_methods_updated] += 1
    return if @dry_run

    record.update!(prepared)
  end

  def apply_std_method_by_name!(src, snapshot_step_id_lookup, steps_in, version_remap, fk, summary)
    step_src_id = src["step_id"]
    step_info = snapshot_step_id_lookup[step_src_id]
    if step_info.nil?
      raise SyncError, "StdMethod #{src['name'].inspect} references unknown snapshot step_id #{step_src_id}"
    end

    step_name = step_info["name"]
    target_step = find_target_step(step_name, step_info["version_id"], version_remap)
    step_keys_in_snapshot = snapshot_step_keys_set(steps_in, version_remap)
    step_key = match_by_version? ? [step_name, remap_fk(step_info["version_id"], version_remap)] : step_name
    pending_new_step = target_step.nil? && step_keys_in_snapshot.include?(step_key)
    if target_step.nil? && !pending_new_step
      raise SyncError,
            "StdMethod #{src['name'].inspect} needs Step #{step_log_label(nil, step_name, step_info['version_id'])} on target " \
            "(missing from snapshot and database)"
    end

    if pending_new_step && @dry_run
      mname = src["name"].to_s
      raise SyncError, "StdMethod row without name (step #{step_name})" if mname.empty?

      log_change(
        :create,
        "StdMethod #{std_method_log_label(nil, nil, mname, step_info['version_id'], step_name: step_name)} (after new Step in same run)"
      )
      summary[:std_methods_created] += 1
      return
    end

    mname = src["name"].to_s
    raise SyncError, "StdMethod row without name (step #{step_name})" if mname.empty?

    prepared = prepare_row_for_model(StdMethod, src, fk)
    prepared["step_id"] = target_step.id

    existing = StdMethod.where(step_id: target_step.id, name: mname).order(:id).to_a
    if existing.size > 1
      raise SyncError,
            "Multiple StdMethod rows for step_id=#{target_step.id} (#{step_log_label(nil, step_name, target_step.version_id)}) " \
            "name=#{mname.inspect}"
    end

    method_label = std_method_log_label(nil, target_step.id, mname, target_step.version_id, step_name: step_name)

    if existing.empty?
      log_change(:create, "StdMethod #{method_label}")
      summary[:std_methods_created] += 1
      return if @dry_run

      StdMethod.create!(prepared)
      return
    end

    record = existing.first
    if record_attributes_match?(record, prepared)
      summary[:std_methods_unchanged] += 1
      return
    end

    log_change(:update, "StdMethod id=#{record.id} #{method_label}")
    log_verbose_diff!(record, prepared)
    summary[:std_methods_updated] += 1
    return if @dry_run

    record.update!(prepared)
  end

  def find_target_steps(name, version_id)
    if match_by_version?
      Step.where(name: name, version_id: version_id).order(:id).to_a
    else
      Step.where(name: name).order(:id).to_a
    end
  end

  def find_target_step(name, source_version_id, version_remap)
    if match_by_version?
      target_version_id = remap_fk(source_version_id, version_remap)
      Step.find_by(name: name, version_id: target_version_id)
    else
      Step.find_by(name: name)
    end
  end

  def step_log_label(id, name, version_id)
    if match_by_id?
      "id=#{id} name=#{name.inspect} version_id=#{version_id}"
    elsif match_by_version?
      "name=#{name.inspect} version_id=#{version_id}"
    else
      "name=#{name.inspect}"
    end
  end

  def std_method_log_label(id, step_id, method_name, version_id, step_name: nil)
    if match_by_id?
      "id=#{id} step_id=#{step_id} name=#{method_name.inspect} version_id=#{version_id}"
    elsif match_by_version?
      "step=#{step_name.inspect} version_id=#{version_id} name=#{method_name.inspect}"
    else
      "step=#{step_name.inspect} name=#{method_name.inspect}"
    end
  end

  def record_attributes_match?(record, prepared)
    prepared.all? do |column, value|
      comparable_column_value(record, column) == comparable_value(column, value)
    end
  end

  def comparable_column_value(record, column)
    comparable_value(column, record.public_send(column))
  end

  def comparable_value(column, value)
    return ActiveModel::Type::Boolean.new.cast(value) if BOOLEAN_COLUMNS.include?(column)
    return timestamp_epoch_seconds(value) if TIMESTAMP_COLUMNS.include?(column)

    v = value
    if json_text_column?(column)
      return nil if v.nil?

      str = v.is_a?(String) ? v : JSON.generate(v)
      normalize_json_string(str)
    end
    v
  end

  # Snapshot JSON stores timestamps as strings without subseconds; compare at second resolution.
  def timestamp_epoch_seconds(value)
    return nil if value.nil?

    time =
      case value
      when ActiveSupport::TimeWithZone, Time
        value
      when String
        Time.zone.parse(value)
      else
        nil
      end
    return nil if time.nil?

    time.utc.to_i
  end

  def json_text_column?(column)
    JSON_TEXT_COLUMNS.values.flatten.include?(column)
  end

  def normalize_json_string(str)
    parsed = JSON.parse(str)
    ReferenceDataStepsStdMethodsSync.deep_sort(parsed)
  rescue JSON::ParserError
    str
  end

  def self.deep_sort(value)
    case value
    when Hash
      value.keys.sort.each_with_object({}) { |k, out| out[k] = deep_sort(value[k]) }
    when Array
      value.map { |e| deep_sort(e) }
    else
      value
    end
  end

  def log_verbose_diff!(record, prepared)
    return unless @verbose

    diffs = []
    prepared.each do |column, new_val|
      old_comp = comparable_column_value(record, column)
      new_comp = comparable_value(column, new_val)
      next if old_comp == new_comp

      diffs << [column, old_comp, new_comp]
    end
    return if diffs.empty?

    name_width = diffs.map { |column, _, _| column.to_s.length }.max
    diffs.each do |column, old_comp, new_comp|
      puts format("           %-*s  %s  ->  %s", name_width + 1, "#{column}:", old_comp.inspect, new_comp.inspect)
    end
  end

  def mode_label
    @dry_run ? "dry-run" : "apply"
  end

  def log_change(action, detail)
    puts format("[%s] %-6s %s", mode_label, action.to_s.upcase, detail)
  end

  def print_summary(
    summary,
    versions_in,
    steps_in,
    docker_images_in = [],
    docker_builds_in = [],
    news_items_in = [],
    cell_ontologies_in = nil,
    ontology_term_types_in = nil,
    upload_types_in = nil,
    project_types_in = nil,
    compliance_schemas_in = nil,
    statuses_in = nil,
    tool_types_in = nil,
    tools_in = nil,
    methods_in = []
  )
    rows = []
    if docker_images_in.any?
      rows << summary_count_row("docker_images", summary, snapshot: docker_images_in.size)
    end
    if docker_builds_in.any?
      rows << summary_count_row("docker_builds", summary, snapshot: docker_builds_in.size)
    end
    if versions_in.any?
      rows << summary_count_row("versions", summary, snapshot: versions_in.size)
    end
    if news_items_in
      rows << summary_count_row("news_items", summary, snapshot: news_items_in.size, deleted: true)
    end
    if cell_ontologies_in
      rows << summary_count_row("cell_ontologies", summary, snapshot: cell_ontologies_in.size, deleted: true)
    end
    if ontology_term_types_in
      rows << summary_count_row("ontology_term_types", summary, snapshot: ontology_term_types_in.size)
    end
    if upload_types_in
      rows << summary_count_row("upload_types", summary, snapshot: upload_types_in.size)
    end
    if project_types_in
      rows << summary_count_row("project_types", summary, snapshot: project_types_in.size)
    end
    if compliance_schemas_in
      rows << summary_count_row("compliance_schemas", summary, snapshot: compliance_schemas_in.size)
    end
    if statuses_in
      rows << summary_count_row("statuses", summary, snapshot: statuses_in.size)
    end
    if tool_types_in
      rows << summary_count_row("tool_types", summary, snapshot: tool_types_in.size)
    end
    if tools_in
      rows << summary_count_row("tools", summary, snapshot: tools_in.size)
    end
    rows << summary_count_row("steps", summary, snapshot: steps_in.size)
    rows << summary_count_row("std_methods", summary, snapshot: methods_in.size)

    puts ""
    puts "Summary (#{mode_label})"
    puts ""
    header = format(
      "  %-22s %9s %9s %10s %9s %9s",
      "table", "created", "updated", "unchanged", "deleted", "snapshot"
    )
    rule = "  #{'-' * (header.length - 2)}"
    puts header
    puts rule
    rows.each { |row| puts format_summary_count_row(row) }
    puts rule
    puts format_summary_count_row(
      {
        name: "total",
        created: rows.sum { |row| row[:created] },
        updated: rows.sum { |row| row[:updated] },
        unchanged: rows.sum { |row| row[:unchanged] },
        deleted: rows.sum { |row| row[:deleted].to_i },
        snapshot: rows.map { |row| row[:snapshot] }.compact.sum
      }
    )

    created_tags = Array(summary[:docker_builds_created_tags]).reject(&:empty?)
    if created_tags.any?
      puts ""
      puts "  docker_builds created tags: #{created_tags.join(', ')}"
    end

    Array(summary[:docker_image_runtime_tag_changes]).each do |change|
      puts "  runtime pin #{change[:name]}:#{change[:major]}: " \
           "#{change[:from] || '(none)'} -> #{change[:to] || '(none)'}"
    end

    changed = rows.select { |row| row[:created].positive? || row[:updated].positive? || row[:deleted].to_i.positive? }
    puts ""
    if changed.empty?
      puts "  no created/updated/deleted rows"
    else
      puts "  changed tables: #{changed.map { |row| row[:name] }.join(', ')}"
    end
    puts "  match key: #{match_by_id? ? 'id' : (match_by_version? ? 'name + version_id' : 'name')}"
    puts "  version filter: id/version_id < #{@max_version_id}" if @max_version_id
    puts "  rolled back (dry-run)" if @dry_run
  end

  def summary_count_row(name, summary, snapshot:, deleted: false)
    {
      name: name,
      created: summary[:"#{name}_created"].to_i,
      updated: summary[:"#{name}_updated"].to_i,
      unchanged: summary[:"#{name}_unchanged"].to_i,
      deleted: deleted ? summary[:"#{name}_deleted"].to_i : nil,
      snapshot: snapshot
    }
  end

  def format_summary_count_row(row)
    format(
      "  %-22s %9s %9s %10s %9s %9s",
      row[:name],
      row[:created],
      row[:updated],
      row[:unchanged],
      row[:deleted].nil? ? "-" : row[:deleted],
      row[:snapshot].nil? ? "-" : row[:snapshot]
    )
  end
end
