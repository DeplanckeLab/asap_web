# frozen_string_literal: true

class ExternalCatalogCandidate < ApplicationRecord
  SOURCES = %w[cellxgene bgee ebi_sc hca hubmap broad_scp allen_abc matkp geo].freeze
  # Prefer better-annotated sources first when SOURCE=all (importer + catalog UI).
  IMPORT_SOURCE_ORDER = %w[cellxgene bgee ebi_sc hca hubmap broad_scp allen_abc matkp geo].freeze
  # awaiting_matrix: the import is paused for a choice of the user who started it: the matrix of an H5AD
  # with several matrices or, when import_resume['choice'] == 'organism', the species (the dataset's tax_id
  # is missing or not in ASAP). Both share the ownership, expiry and cancel rules below.
  IMPORT_STATUSES = %w[idle importing awaiting_matrix failed].freeze
  # An unanswered matrix choice is cancelled (download deleted, candidate freed) after this long.
  MATRIX_CHOICE_TTL = 2.hours
  # import_resume['choice'] of an import paused for the user, who continues in the project form.
  FORM_CHOICE = 'form'
  SERIES_IDENTIFIER_KINDS = %w[geo_series array_express bioproject ega_study].freeze
  COLLECTION_URL_RE = %r{/collections/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})}i

  belongs_to :import_project, class_name: 'Project', optional: true, inverse_of: :external_catalog_candidates
  belongs_to :import_user, class_name: 'User', optional: true
  belongs_to :external_catalog_collection, optional: true, inverse_of: :external_catalog_candidates
  has_many :external_catalog_candidate_projects, dependent: :delete_all, inverse_of: :external_catalog_candidate
  has_many :matched_projects, through: :external_catalog_candidate_projects, source: :project

  before_validation :assign_series_fields
  # A paused import keeps its download (several GB for large H5ADs); free it when the entry
  # goes away instead of waiting for MATRIX_CHOICE_TTL (or forever, for a deleted row).
  after_commit :release_matrix_choice_of_removed_entry, on: %i[update destroy]

  validates :source, presence: true, inclusion: { in: SOURCES }
  validates :external_id, presence: true
  validates :provider_tag, presence: true
  validates :import_status, inclusion: { in: IMPORT_STATUSES }
  validates :external_id, uniqueness: { scope: :source }

  scope :for_source, ->(source) { where(source: source) if source.present? }
  scope :for_project_type, ->(tag) { where(project_type_tag: tag) if tag.present? }
  scope :not_importing, -> { where.not(import_status: 'importing') }
  scope :importable, -> { current.where(import_status: %w[idle failed]) }
  # Obsolete = gone from upstream / curated out. Test rows (blank url) may be deleted instead.
  scope :current, -> { where(obsolete: false) }
  scope :obsolete_only, -> { where(obsolete: true) }
  scope :test_entry, -> { where("url IS NULL OR BTRIM(url) = ''") }
  scope :non_test_entry, -> { where.not("url IS NULL OR BTRIM(url) = ''") }
  scope :search_q, lambda { |q|
    next all if q.blank?

    pattern = "%#{sanitize_sql_like(q.to_s.strip)}%"
    where(
      'title ILIKE ? OR external_id ILIKE ? OR filename ILIKE ? OR series_key ILIKE ? OR collection_id ILIKE ? OR dois_json ILIKE ? OR pmids_json ILIKE ? OR identifiers_json ILIKE ?',
      pattern, pattern, pattern, pattern, pattern, pattern, pattern, pattern
    )
  }
  # Filter by observation count (cells for sc, samples for bulk). Omits unknown n_obs.
  scope :for_n_obs_between, lambda { |min_n_obs, max_n_obs|
    scope = all
    scope = scope.where('n_obs >= ?', min_n_obs.to_i) if min_n_obs.present?
    scope = scope.where('n_obs <= ?', max_n_obs.to_i) if max_n_obs.present?
    scope
  }

  def self.n_obs_bounds
    row = current.where.not(n_obs: nil).pick(Arel.sql('MIN(n_obs), MAX(n_obs)'))
    return nil if row.blank? || row[0].nil? || row[1].nil?

    { min: row[0].to_i, max: row[1].to_i }
  end
  # Logical browse/import order: preferred source, CELLxGENE/HCA collection (or DOI/GEO
  # series when there is no collection), title, then organism.
  # Collection members stay together even when some rows have a DOI series_key and
  # others only have collection:<uuid> — sorting by series_key alone splits them.
  scope :ordered_for_catalog, lambda {
    order(
      Arel.sql(import_source_order_sql),
      Arel.sql("COALESCE(collection_id, series_key, '') ASC"),
      Arel.sql("COALESCE(series_key, '') ASC"),
      Arel.sql("LOWER(COALESCE(title, '')) ASC"),
      Arel.sql('tax_id ASC NULLS LAST'),
      id: :asc
    )
  }
  # Catalog list page: smallest matrices first, then file size when dims are unknown.
  scope :ordered_by_size, lambda {
    order(
      Arel.sql('n_obs ASC NULLS LAST'),
      Arel.sql('n_vars ASC NULLS LAST'),
      filesize: :asc,
      id: :asc
    )
  }

  def self.import_source_order_sql
    cases = IMPORT_SOURCE_ORDER.each_with_index.map do |source, index|
      "WHEN #{connection.quote(source)} THEN #{index}"
    end
    "CASE source #{cases.join(' ')} ELSE #{IMPORT_SOURCE_ORDER.size} END ASC"
  end

  # Group key used to keep related datasets together (collection, else DOI/GEO series).
  def catalog_group_key
    collection_id.to_s.strip.presence || series_key.to_s.strip.presence || "id:#{id}"
  end

  # Take up to +count+ candidates in catalog order. If that slice starts a second
  # collection, also take the rest of the last collection so COUNT cannot leave
  # Figure 3 behind after importing Figure 1 and Figure 2.
  # A batch that is entirely one collection is truncated at COUNT.
  def self.take_for_import(count)
    ordered = all.ordered_for_catalog
    return ordered.to_a if count.blank?

    n = Integer(count)
    rows = ordered.limit(n).to_a
    return rows if rows.empty? || rows.size < n

    return rows if rows.map(&:catalog_group_key).uniq.size <= 1

    last = rows.last
    extra = ordered.where.not(id: rows.map(&:id))
    extra =
      if last.collection_id.present?
        extra.where(collection_id: last.collection_id)
      elsif last.series_key.present?
        extra.where(series_key: last.series_key)
      else
        return rows
      end
    rows + extra.to_a
  end

  # Candidate ids that already have a live ASAP project via ProviderProject.
  def self.ids_already_in_asap
    joins(
      "INNER JOIN providers ON providers.tag = external_catalog_candidates.provider_tag
       INNER JOIN provider_projects ON provider_projects.provider_id = providers.id
         AND provider_projects.key = external_catalog_candidates.external_id
       INNER JOIN projects_provider_projects
         ON projects_provider_projects.provider_project_id = provider_projects.id
       INNER JOIN projects ON projects.id = projects_provider_projects.project_id"
    )
      .where('projects.being_deleted IS NULL OR projects.being_deleted = ?', false)
      .distinct
      .pluck(:id)
  end

  def self.not_yet_in_asap
    in_asap = ids_already_in_asap
    in_asap.empty? ? all : where.not(id: in_asap)
  end

  def self.collection_id_from_source_page_url(url)
    return nil if url.blank?

    match = url.to_s.match(COLLECTION_URL_RE)
    match && match[1].presence
  end

  # Stable series key for grouping related datasets.
  # Priority: DOI > GEO/ArrayExpress/BioProject/EGA accession > CELLxGENE collection.
  def self.build_series_key(source:, external_id:, dois:, identifiers:, collection_id:)
    doi = Array(dois).filter_map { |d| ExternalCatalog::ReferenceIds.normalize_doi(d) }.first
    return "doi:#{doi}" if doi.present?

    if source.to_s == 'geo'
      gse = external_id.to_s.strip
      gse = gse.upcase if gse.match?(/\AGSE\d+\z/i)
      return "geo_series:#{gse}" if gse.present?
    end

    if source.to_s == 'ebi_sc'
      acc = external_id.to_s.strip
      return "array_express:#{acc}" if acc.present?
    end

    if source.to_s == 'broad_scp'
      acc = external_id.to_s.strip
      return "scp:#{acc}" if acc.present?
    end

    if source.to_s == 'hubmap'
      acc = external_id.to_s.strip
      return "hubmap:#{acc}" if acc.present?
    end

    if source.to_s == 'allen_abc'
      acc = external_id.to_s.strip
      return "allen_abc:#{acc}" if acc.present?
    end

    if source.to_s == 'matkp'
      acc = external_id.to_s.strip
      return "matkp:#{acc}" if acc.present?
    end

    Array(identifiers).each do |raw|
      kind, value =
        if raw.is_a?(Hash)
          [raw[:kind] || raw['kind'], raw[:value] || raw['value'] || raw[:id] || raw['id']]
        else
          [nil, raw]
        end
      ident = ExternalCatalog::ReferenceIds.identifier_hash(kind: kind, value: value)
      next unless ident
      next unless SERIES_IDENTIFIER_KINDS.include?(ident[:kind].to_s)

      return "#{ident[:kind]}:#{ident[:value].to_s.strip}"
    end

    cid = collection_id.to_s.strip.presence
    return "collection:#{cid}" if cid.present?

    nil
  end

  def provider
    @provider ||= Provider.find_by(tag: provider_tag)
  end

  def provider_project
    return nil unless provider

    ProviderProject.find_by(provider_id: provider.id, key: external_id.to_s)
  end

  def asap_projects
    ids = []
    ids << import_project_id if import_project_id.present?
    ids.concat(external_catalog_candidate_projects.pluck(:project_id))
    pp = provider_project
    if pp
      ids.concat(pp.projects.where(being_deleted: [false, nil]).pluck(:id))
    end
    return Project.none if ids.empty?

    Project.where(id: ids.uniq, being_deleted: [false, nil])
  end

  def already_in_asap?
    asap_projects.exists?
  end

  def has_attached_asap_projects?
    return true if already_in_asap?
    return false if import_project_id.blank?

    import_project.present? && !import_project.being_deleted
  end

  # Record a many-to-many match. Does not change import_project_id (official import only).
  # Prefer keeping an 'import' link_kind if one already exists for this pair.
  def link_matched_project!(project, link_kind: 'content_match')
    raise ArgumentError, 'project required' unless project
    kind = link_kind.to_s
    raise ArgumentError, "Unknown link_kind #{kind}" unless ExternalCatalogCandidateProject::LINK_KINDS.include?(kind)

    row = external_catalog_candidate_projects.find_or_initialize_by(project_id: project.id)
    if row.new_record?
      row.link_kind = kind
      row.save!
    elsif row.link_kind != 'import' && kind == 'import'
      row.update!(link_kind: 'import')
    end
    row
  end

  # Link a public ASAP project to catalog candidates when it becomes reportable.
  # Covers clones (shared ProviderProject) and independently created projects that reuse
  # the same input bytes + preparsing options (user may ignore the preparsing warning).
  # Non-public / deleted projects are skipped — they are not useful to report.
  def self.sync_catalog_links_for_public_project!(project)
    raise ArgumentError, 'project required' unless project
    return [] unless project.public?
    return [] if project.being_deleted

    linked =
      sync_provider_links_for_public_project!(project) +
      sync_content_match_links_for_public_project!(project)
    assign_project_collection_for_public_project!(project)
    linked
  end

  # Via ProviderProject keys (clone copies providers; catalog imports attach them).
  def self.sync_provider_links_for_public_project!(project)
    raise ArgumentError, 'project required' unless project
    return [] unless project.public?
    return [] if project.being_deleted

    linked = []
    project.provider_projects.includes(:provider).find_each do |pp|
      tag = pp.provider&.tag
      next if tag.blank?
      key = pp.key.to_s
      next if key.blank?

      where(provider_tag: tag, external_id: key).find_each do |candidate|
        kind = candidate.import_project_id == project.id ? 'import' : 'provider_match'
        linked << candidate.link_matched_project!(project, link_kind: kind)
      end
    end
    linked
  end

  # Via same input_content_sha256 + input_preparsing_fingerprint as projects already
  # tied to candidates (import_project_id, join rows, or shared providers).
  def self.sync_content_match_links_for_public_project!(project)
    raise ArgumentError, 'project required' unless project
    return [] unless project.public?
    return [] if project.being_deleted

    sha = project.input_content_sha256.to_s.presence
    fp = project.input_preparsing_fingerprint.to_s.presence
    return [] if sha.blank? || fp.blank?

    sibling_ids = Project.where(
      input_content_sha256: sha,
      input_preparsing_fingerprint: fp
    ).where('being_deleted IS NOT TRUE').where.not(id: project.id).pluck(:id)
    return [] if sibling_ids.empty?

    candidate_ids = ExternalCatalogCandidateProject.where(project_id: sibling_ids).pluck(:external_catalog_candidate_id)
    candidate_ids.concat(where(import_project_id: sibling_ids).pluck(:id))

    ProviderProject.joins(:projects, :provider)
                   .where(projects: { id: sibling_ids })
                   .pluck('providers.tag', 'provider_projects.key')
                   .uniq
                   .each do |tag, key|
      next if tag.blank? || key.blank?

      candidate_ids.concat(where(provider_tag: tag, external_id: key.to_s).pluck(:id))
    end

    candidate_ids = candidate_ids.uniq
    return [] if candidate_ids.empty?

    linked = []
    where(id: candidate_ids).find_each do |candidate|
      kind = candidate.import_project_id == project.id ? 'import' : 'content_match'
      linked << candidate.link_matched_project!(project, link_kind: kind)
    end
    linked
  end

  # Assign ASAP project_collections from catalog candidate collection_id when blank.
  # Does not overwrite an existing (possibly manual) project_collection_id.
  def self.assign_project_collection_for_public_project!(project)
    raise ArgumentError, 'project required' unless project
    return nil unless project.public?
    return nil if project.being_deleted
    return nil if project.project_collection_id.present?

    candidates = []
    project.provider_projects.includes(:provider).find_each do |pp|
      tag = pp.provider&.tag
      next if tag.blank?

      candidates.concat(where(provider_tag: tag, external_id: pp.key.to_s).to_a)
    end
    if project.respond_to?(:matched_external_catalog_candidates)
      candidates.concat(project.matched_external_catalog_candidates.to_a)
    end
    candidates.uniq!(&:id)

    candidate =
      candidates.find { |c| c.import_project_id == project.id && c.collection_id.present? } ||
      candidates.find { |c| %w[cellxgene hca broad_scp].include?(c.source.to_s) && c.collection_id.present? }
    return nil unless candidate

    collection_id = candidate.collection_id.to_s.strip
    return nil if collection_id.blank?

    collection_url =
      case candidate.source.to_s
      when 'cellxgene'
        "https://cellxgene.cziscience.com/collections/#{collection_id}"
      when 'hca'
        "https://data.humancellatlas.org/explore/projects/#{collection_id}"
      when 'broad_scp'
        ExternalCatalog::BroadScpCatalog.collection_page_url(collection_id)
      else
        candidate.source_page_url.to_s.presence
      end

    ecc = candidate.external_catalog_collection
    title =
      if ecc&.title.present? && ecc.title != "#{ecc.source} collection #{ecc.external_key}"
        ecc.title
      else
        nil
      end

    collection = ProjectCollection.upsert_from_catalog!(
      source: candidate.source.to_s,
      external_key: collection_id,
      title: title,
      description: ecc&.description,
      source_page_url: collection_url || ecc&.source_page_url
    )
    project.update!(project_collection_id: collection.id)
    collection
  end

  # Ensure external_catalog_collections exist for candidates that already have collection_id.
  def self.backfill_catalog_collections!
    updated = 0
    current.where.not(collection_id: [nil, '']).find_each do |candidate|
      next unless %w[cellxgene hca broad_scp].include?(candidate.source.to_s)

      collection_id = candidate.collection_id.to_s.strip
      next if collection_id.blank?

      collection_url =
        case candidate.source.to_s
        when 'cellxgene'
          "https://cellxgene.cziscience.com/collections/#{collection_id}"
        when 'hca'
          "https://data.humancellatlas.org/explore/projects/#{collection_id}"
        when 'broad_scp'
          ExternalCatalog::BroadScpCatalog.collection_page_url(collection_id)
        end

      # Do not use dataset title as collection title — keep placeholder until catalog sync
      # provides the real collection name.
      catalog_collection = ExternalCatalogCollection.upsert_from_catalog!(
        source: candidate.source.to_s,
        external_key: collection_id,
        title: nil,
        description: nil,
        source_page_url: collection_url
      )
      next if candidate.external_catalog_collection_id == catalog_collection.id

      candidate.update_column(:external_catalog_collection_id, catalog_collection.id)
      updated += 1
    end
    updated
  end

  def importing?
    import_status.to_s == 'importing'
  end

  def failed?
    import_status.to_s == 'failed'
  end

  def awaiting_matrix?
    import_status.to_s == 'awaiting_matrix'
  end

  # Paused for the user (awaiting_matrix, the historical name): species, matrix, text parsing... are chosen
  # in the project form, opened on the kept download. Pauses from before the form had no download to open.
  def awaiting_form?
    awaiting_matrix? && import_resume['choice'] == FORM_CHOICE && pending_download_fu.present?
  end

  # State kept while awaiting_matrix: choice ('form'), fu_id (the download), reason (organism, matrix, text,
  # archive, dataset), version_id, skip_archive, sandbox_key_digest (guest imports; the raw key stays in the
  # guest's session), awaiting_since, organism_id (species resolved from the catalog), suggested_organism_id
  # and suggestion (species found in the file), tax_id and organism_label (what the catalog said).
  def import_resume
    parsed = JSON.parse(import_resume_json.to_s)
    parsed.is_a?(Hash) ? parsed : {}
  rescue JSON::ParserError
    {}
  end

  def await_form_choice!(fu:, reason:, version_id:, skip_archive:, sandbox_key: nil, organism_id: nil,
                         suggested_organism_id: nil, suggestion: nil, tax_id: nil, organism_label: nil)
    update!(
      import_status: 'awaiting_matrix',
      import_error: nil,
      import_resume_json: {
        'choice' => FORM_CHOICE,
        'reason' => reason.to_s,
        'fu_id' => fu.id,
        'version_id' => version_id,
        'skip_archive' => skip_archive ? true : false,
        'sandbox_key_digest' => self.class.sandbox_key_digest(sandbox_key),
        'awaiting_since' => Time.current.iso8601,
        'organism_id' => organism_id.presence&.to_i,
        'suggested_organism_id' => suggested_organism_id.presence&.to_i,
        'suggestion' => suggestion,
        'tax_id' => tax_id,
        'organism_label' => organism_label
      }.compact.to_json
    )
  end

  # The download kept for the project form while awaiting it.
  def pending_download_fu
    return nil unless awaiting_matrix?

    fu_id = import_resume['fu_id']
    fu_id.present? ? Fu.find_by(id: fu_id) : nil
  end

  # Species the project form starts with: the catalog's, else the one found in the file.
  def form_organism_id
    (import_resume['organism_id'] || import_resume['suggested_organism_id']).presence&.to_i
  end

  # Only whoever started the import may choose: the same signed-in user, or the same guest session.
  def matrix_choice_owner?(user:, sandbox_key:)
    return false unless awaiting_matrix?

    import_owner?(user: user, sandbox_key: sandbox_key)
  end

  # Whoever started the import: the guest session of its sandbox key, or the signed-in user.
  def import_owner?(user:, sandbox_key:)
    digest = import_resume['sandbox_key_digest'].to_s
    if digest.present?
      sandbox_key.present? &&
        ActiveSupport::SecurityUtils.secure_compare(Digest::SHA256.hexdigest(sandbox_key.to_s), digest)
    else
      user.present? && import_user_id.present? && import_user_id.to_i == user.id
    end
  end

  def matrix_choice_expired?
    return false unless awaiting_matrix?

    since = begin
      Time.zone.parse(import_resume['awaiting_since'].to_s)
    rescue ArgumentError
      nil
    end
    since.nil? || since < MATRIX_CHOICE_TTL.ago
  end

  # Cancel (or expire) a pending choice: delete the download, which can be several GB, and free the candidate.
  def cancel_matrix_choice!
    return false unless awaiting_matrix?

    discard_kept_download!
    update!(import_status: 'idle', import_error: nil, import_resume_json: nil)
    ExternalCatalog::ImportProgress.clear(id)
    true
  end

  # Marked obsolete (catalog sync, admin) or deleted while awaiting a choice.
  def release_matrix_choice_of_removed_entry
    return unless awaiting_matrix?

    if destroyed?
      discard_kept_download!
    elsif saved_change_to_obsolete?(to: true)
      cancel_matrix_choice!
    end
  rescue StandardError => e
    Rails.logger.warn(
      "[ExternalCatalogCandidate] could not release matrix choice of removed candidate=#{id}: #{e.class} #{e.message}"
    )
  end

  # The download kept in import_resume_json (while awaiting a choice, or during the resumed run).
  def discard_kept_download!
    self.class.discard_unused_download!(import_resume['fu_id'], user_id: import_user_id)
  end

  # Delete a catalog download (Fu row and upload dir) unless a project uses it. Returns true when deleted.
  def self.discard_unused_download!(fu_id, user_id: nil)
    return false if fu_id.blank?

    scope = Fu.where(id: fu_id)
    # nil: a guest download handed to the project form belongs to the guest session (fus.user_id nil).
    scope = scope.where(user_id: [user_id, nil]) if user_id.present?
    fu = scope.first
    return false if fu.nil? || fu.project_id.present? || Project.exists?(fu_id: fu.id)

    upload_dir = begin
      fu.upload_dir
    rescue StandardError
      nil
    end
    fu.destroy!
    FileUtils.rm_rf(upload_dir) if upload_dir && File.directory?(upload_dir)
    true
  end

  def self.release_expired_matrix_choices!
    released = 0
    where(import_status: 'awaiting_matrix').find_each do |candidate|
      next unless candidate.matrix_choice_expired?

      released += 1 if candidate.cancel_matrix_choice!
    rescue StandardError => e
      Rails.logger.warn(
        "[ExternalCatalogCandidate] could not release matrix choice candidate=#{candidate.id}: #{e.class} #{e.message}"
      )
    end
    released
  end

  def scfair_validation_error?
    import_error.to_s.match?(/scFAIR/i)
  end

  def import_job_in_flight?
    self.class.import_job_in_flight?(id)
  end

  # Marker in import_resume_json for a run driven by ExternalCatalogImportCandidateJob (web UI), as
  # opposed to the external_catalog:import rake, which imports inline with no Solid Queue job.
  IMPORT_JOB_MARKER = 'job'

  def importing_via_job?
    importing? && import_resume[IMPORT_JOB_MARKER] == true
  end

  # Guest imports keep this digest of the guest's sandbox key in import_resume_json (the raw key stays in
  # the guest's session): the import ends up as that guest's sandbox project.
  def self.sandbox_key_digest(sandbox_key)
    sandbox_key.present? ? Digest::SHA256.hexdigest(sandbox_key.to_s) : nil
  end

  # The import (running, or paused on a matrix choice) that will replace this guest's sandbox project.
  def self.ongoing_import_for_sandbox(sandbox_key)
    digest = sandbox_key_digest(sandbox_key)
    return nil if digest.nil?

    where(import_status: %w[importing awaiting_matrix])
      .where('import_resume_json LIKE ?', "%#{digest}%")
      .order(updated_at: :desc)
      .detect { |candidate| candidate.import_resume['sandbox_key_digest'] == digest }
  end

  # When this run started (set by the controller and again by the job); nil for older rows.
  def import_started_at
    raw = import_resume['started_at'].to_s
    raw.present? ? Time.zone.parse(raw) : nil
  rescue ArgumentError
    nil
  end

  # Whether this (guest) import already produced the given sandbox project: imports create it only after
  # download and preparsing, so until then the sandbox (if any) is an older project the import will replace.
  def produced_sandbox_project?(project)
    return false if project.nil?

    started = import_started_at
    return import_project_id.present? && import_project_id == project.id if started.nil?

    project.created_at >= started
  end

  # The guest started another sandbox project: this import would replace it (or was replaced by it), so stop it.
  # A running job notices the flag at its next step and ends itself; with no live job, free the candidate here.
  def cancel_for_new_sandbox!
    if awaiting_matrix?
      cancel_matrix_choice!
    elsif importing?
      if import_job_in_flight?
        ExternalCatalog::ImportProgress.request_cancel!(id)
      else
        update!(import_status: 'idle', import_error: nil, import_resume_json: nil)
        ExternalCatalog::ImportProgress.clear(id)
      end
    end
    true
  end

  # error: nil frees the candidate (idle, rake cleanup); a message marks it failed so whoever
  # watches the import in the UI learns it stopped instead of seeing the overlay vanish.
  def release_if_stale_importing!(error: nil)
    return false unless importing?
    return false if import_job_in_flight?

    if error.present?
      update!(import_status: 'failed', import_error: error, import_resume_json: nil)
      ExternalCatalog::ImportProgress.report(id, step: 'failed', import_error: error, message: error)
    else
      update!(import_status: 'idle', import_resume_json: nil)
    end
    true
  end

  # Catalog import is driven by the rake or by an explicit UI enqueue.
  # A killed rake leaves import_status=importing with no Solid Queue job. A worker killed
  # mid-run leaves the job unfinished with a failed execution: not in flight either.
  def self.import_job_in_flight?(candidate_id)
    return false unless defined?(SolidQueue::Job)
    return false unless SolidQueue::Job.table_exists?
    return false if candidate_id.nil?

    jobs = SolidQueue::Job.where(class_name: 'ExternalCatalogImportCandidateJob', finished_at: nil)
    jobs = jobs.where.not(id: SolidQueue::FailedExecution.select(:job_id)) if defined?(SolidQueue::FailedExecution)
    jobs.any? do |job|
      args = job.arguments
      first = args.is_a?(Hash) ? (args['arguments'] || args[:arguments] || []).first : nil
      first.to_i == candidate_id.to_i
    end
  end

  def self.release_stale_importing!
    released = 0
    where(import_status: 'importing').find_each do |candidate|
      released += 1 if candidate.release_if_stale_importing!
    end
    released
  end

  def can_create_project?(accessible_asap_projects: nil)
    return false if obsolete?
    return false if importing? && import_job_in_flight?
    return false if awaiting_matrix? && !matrix_choice_expired?

    blocking =
      if accessible_asap_projects
        Array(accessible_asap_projects)
      else
        asap_projects.to_a
      end
    blocking.empty?
  end

  # Projects already linked that this user (or guest) can open.
  # Guests: public only. Signed-in: public, owned, or shared with view_perm.
  def asap_projects_accessible_to(user)
    scope = asap_projects
    ids = scope.where(public: true).pluck(:id)
    if user.present?
      ids.concat(scope.where(user_id: user.id).pluck(:id))
      ids.concat(
        scope.joins(:shares).where(shares: { user_id: user.id, view_perm: true }).pluck(:id)
      )
    end
    scope.where(id: ids.uniq)
  end

  def test_entry?
    url.blank?
  end

  def can_mark_obsolete?
    !obsolete?
  end

  def mark_obsolete!
    raise ArgumentError, 'Candidate is already obsolete' unless can_mark_obsolete?

    update!(obsolete: true)
  end

  def dois
    parse_json_array(dois_json)
  end

  def pmids
    parse_json_array(pmids_json)
  end

  def identifiers
    parse_json_array(identifiers_json)
  end

  # "cells" for single-cell, "samples" for bulk.
  def matrix_obs_unit
    project_type_tag.to_s == 'bulk' ? 'samples' : 'cells'
  end

  def parsed_attrs
    return {} if attrs_json.blank?

    JSON.parse(attrs_json)
  rescue JSON::ParserError
    {}
  end

  def to_entry
    ExternalCatalog::Entry.new(
      source: source,
      external_id: external_id,
      title: title,
      url: url,
      tax_id: tax_id,
      organism_label: organism_label,
      filesize: filesize.to_i,
      n_obs: n_obs,
      n_vars: n_vars,
      project_type_tag: project_type_tag.presence || 'sc',
      format_kind: format_kind.presence&.to_sym,
      filename: filename,
      dois: dois,
      pmids: pmids,
      identifiers: identifiers,
      source_page_url: source_page_url,
      collection_id: collection_id.presence || external_catalog_collection&.external_key,
      collection_title: external_catalog_collection&.title,
      collection_description: external_catalog_collection&.description,
      companion_files: companion_files_from_attrs,
      n_datasets: n_datasets,
      datasets: archive_datasets.presence
    )
  end

  # Datasets in the candidate's archive (one per GEO sample in a single-cell RAW.tar), nil when unknown.
  def n_datasets
    n = parsed_attrs['n_datasets'].to_i
    n.positive? ? n : nil
  end

  # Datasets listed in the candidate's archive (see ExternalCatalog::Entry#datasets), [] when not listed.
  def archive_datasets
    raw = parsed_attrs['datasets']
    raw.is_a?(Array) ? raw.select { |d| d.is_a?(Hash) && d['matrices'].is_a?(Array) } : []
  end

  # Matrices of the listed datasets whose dimensions are known.
  def archive_matrices_with_dims
    archive_datasets.flat_map { |d| d['matrices'] }.select { |m| m['nber_rows'].to_i.positive? && m['nber_cols'].to_i.positive? }
  end

  def companion_files_from_attrs
    raw = parsed_attrs['companion_files']
    return nil unless raw.is_a?(Array) && raw.any?

    raw.map do |item|
      next unless item.is_a?(Hash)

      {
        role: (item['role'] || item[:role]).to_s,
        url: (item['url'] || item[:url]).to_s,
        filename: (item['filename'] || item[:filename]).to_s
      }
    end.compact
  end

  def self.upsert_from_entry!(entry)
    raise ArgumentError, 'entry required' unless entry

    record = find_or_initialize_by(source: entry.source.to_s, external_id: entry.external_id.to_s)
    collection_id =
      entry.collection_id.to_s.presence ||
      collection_id_from_source_page_url(entry.source_page_url)

    catalog_collection = nil
    if collection_id.present? && %w[cellxgene hca broad_scp].include?(entry.source.to_s)
      collection_url =
        case entry.source.to_s
        when 'cellxgene'
          "https://cellxgene.cziscience.com/collections/#{collection_id}"
        when 'hca'
          "https://data.humancellatlas.org/explore/projects/#{collection_id}"
        when 'broad_scp'
          ExternalCatalog::BroadScpCatalog.collection_page_url(collection_id)
        end
      catalog_collection = ExternalCatalogCollection.upsert_from_catalog!(
        source: entry.source.to_s,
        external_key: collection_id,
        title: entry.collection_title,
        description: entry.collection_description,
        source_page_url: collection_url || entry.source_page_url
      )
    end

    attrs = record.parsed_attrs
    companions = Array(entry.companion_files).filter_map do |item|
      next unless item.is_a?(Hash)

      role = (item[:role] || item['role']).to_s
      url = (item[:url] || item['url']).to_s
      filename = (item[:filename] || item['filename']).to_s
      next if role.blank? || url.blank?

      { 'role' => role, 'url' => url, 'filename' => filename }
    end
    if companions.any?
      attrs['companion_files'] = companions
    else
      attrs.delete('companion_files')
    end
    if entry.n_datasets.to_i.positive?
      attrs['n_datasets'] = entry.n_datasets.to_i
    else
      attrs.delete('n_datasets')
    end
    if entry.datasets.present?
      attrs['datasets'] = entry.datasets.as_json
    else
      attrs.delete('datasets')
    end

    record.assign_attributes(
      provider_tag: entry.provider_tag,
      title: entry.title.to_s.presence || entry.external_id.to_s,
      organism_label: entry.organism_label,
      tax_id: entry.tax_id,
      project_type_tag: entry.project_type_tag.presence || 'sc',
      format_kind: entry.format_kind.to_s.presence,
      filename: entry.filename,
      filesize: entry.filesize.to_i,
      n_obs: entry.n_obs,
      n_vars: entry.n_vars,
      url: entry.url,
      source_page_url: entry.source_page_url,
      collection_id: collection_id,
      external_catalog_collection_id: catalog_collection&.id,
      dois_json: entry.normalized_dois.to_json,
      pmids_json: entry.normalized_pmids.to_json,
      identifiers_json: entry.normalized_identifiers.to_json,
      attrs_json: attrs.present? ? attrs.to_json : nil,
      last_seen_at: Time.current,
      obsolete: false
    )
    record.import_status = 'idle' if record.import_status.blank?
    record.save!
    record
  end

  private

  def assign_series_fields
    self.collection_id = collection_id.presence ||
                         self.class.collection_id_from_source_page_url(source_page_url)
    self.series_key = self.class.build_series_key(
      source: source,
      external_id: external_id,
      dois: dois,
      identifiers: identifiers,
      collection_id: collection_id
    )
  end

  def parse_json_array(raw)
    return [] if raw.blank?

    value = JSON.parse(raw)
    value.is_a?(Array) ? value : []
  rescue JSON::ParserError
    []
  end
end
