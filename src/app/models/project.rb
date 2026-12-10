require "shellwords"

class Project < ApplicationRecord
  include Elasticsearch::Model
  include Elasticsearch::Model::Callbacks
  # Tests share the dev Elasticsearch server (same ELASTICSEARCH_URL), so they need their own
  # index; otherwise test projects land in the dev "projects" index with ids missing from the dev DB.
  index_name Rails.env.test? ? "projects_test" : "projects"
  before_save :sanitize_non_raw_text_parsing_attrs!

  validates :key, presence: true, uniqueness: { case_sensitive: true }
  # The key is a directory name under USER_DATA_DIR and appears in URLs: letters and digits only.
  validates :key, format: { with: /\A[a-z0-9]{1,32}\z/, message: 'must be 1-32 lowercase letters or digits' },
                  if: -> { new_record? || will_save_change_to_key? }
  # How the scFAIR H5AD export handles genes sharing an Ensembl ID (Scfair::GenePolicy); nil until chosen.
  validates :scfair_gene_policy, inclusion: { in: Scfair::GenePolicy::POLICIES.keys }, allow_nil: true
  # Cancel active compute before cascade-destroy removes run rows (slurm_job_id /
  # command_json). Without this, project destroy left SLURM/Docker/R orphans.
  # Remove fus rows (raw delete) so upload rows cannot block project delete.
  # Both use prepend; kill is declared second so it runs first among them.
  before_destroy :purge_fus_for_project_destroy!, prepend: true
  before_destroy :kill_active_runs_for_project_destroy!, prepend: true
  # Drop the on-disk project tree after the DB row is gone. Done in after_commit so a
  # large rm_rf does not hold the destroy transaction open (UI destroy previously left
  # USER_DATA_DIR/<user>/<key>/ behind as orphan project directories).
  after_commit :remove_project_filesystem_after_destroy!, on: :destroy
  # Terminal runs are archived via Run#before_destroy when dependent: :destroy runs.

  # Associations
  belongs_to :user, optional: true
  belongs_to :organism, optional: true
  belongs_to :status, optional: true
  belongs_to :step, optional: true
  belongs_to :project_type, optional: true
  belongs_to :project_cell_set, optional: true
  belongs_to :version, optional: true
  belongs_to :archive_status, optional: true
  belongs_to :project_origin
  belongs_to :project_collection, optional: true, inverse_of: :projects
  belongs_to :cloned_project, class_name: 'Project', foreign_key: 'cloned_project_id', optional: true
  belongs_to :exported_project, class_name: 'Project', foreign_key: 'exported_project_id', optional: true, inverse_of: :exported_to_projects
  belongs_to :root_project, class_name: 'Project', foreign_key: 'root_project_id', optional: true, inverse_of: :lineage_clone_projects
  has_many :lineage_clone_projects, class_name: 'Project', foreign_key: 'root_project_id', dependent: :nullify, inverse_of: :root_project
  has_many :exported_to_projects, class_name: 'Project', foreign_key: 'exported_project_id', dependent: :nullify, inverse_of: :exported_project
  before_validation :ensure_default_project_origin
  # Default association omits heavy JSON (headers_json). Use Annot.find / headers_json_value when needed.
  has_many :annots, -> { light }, dependent: :destroy
  has_many :annots_light, -> { light }, class_name: 'Annot', foreign_key: :project_id, inverse_of: :project
  has_many :annot_cell_sets, inverse_of: :project
  has_many :annotation_statuses, dependent: :destroy, inverse_of: :project
  has_many :ot_projects, dependent: :destroy
  has_many :ott_projects, dependent: :destroy
  has_many :compliance_mappings, dependent: :destroy
  has_many :compliance_validations, dependent: :destroy
  has_many :reqs, dependent: :destroy
  has_many :runs, dependent: :destroy
  has_many :project_steps, dependent: :destroy
  has_many :project_view_logs, dependent: :delete_all
  has_many :shares, dependent: :destroy
  has_many :checkpoints, dependent: :destroy
  has_many :projects_provider_projects, dependent: :delete_all
  has_many :provider_projects, through: :projects_provider_projects
  has_many :articles_projects, dependent: :delete_all
  has_many :articles, through: :articles_projects
  has_many :exp_entries_projects, dependent: :delete_all
  has_many :exp_entries, through: :exp_entries_projects
  # Catalog import pointer: keep candidate row, clear link when project is deleted.
  has_many :external_catalog_candidates,
           class_name: 'ExternalCatalogCandidate',
           foreign_key: :import_project_id,
           dependent: :nullify,
           inverse_of: :import_project
  has_many :external_catalog_candidate_projects, dependent: :delete_all, inverse_of: :project
  has_many :matched_external_catalog_candidates,
           through: :external_catalog_candidate_projects,
           source: :external_catalog_candidate
  has_many :fus
  has_many :module_score_requests, dependent: :destroy

  # Project-local Fu storage (fus/<fu_id>/ under this project's directory).
  def fu_storage_dir
    return nil unless fu_id

    fu = Fu.find_by(id: fu_id)
    return fu.upload_dir_for_project(self) if fu

    upload_root = data_dir + 'fus' + fu_id.to_s
    upload_root if upload_root.directory?
  end

  def find_fu_for_upload
    Fu.resolve_for_project(self)
  end

  def data_dir
    user_data_dir = ENV["USER_DATA_DIR"] || Rails.root.join('storage', 'user_data').to_s
    Pathname.new(user_data_dir) + user_id.to_s + key
  end

  # Elasticsearch settings
  settings index: {
    number_of_shards: 1,
    analysis: {
      normalizer: {
        lowercase_normalizer: {
          type: 'custom',
          filter: ['lowercase']
        }
      },
      tokenizer: {
        hyphen_preserving: {
          type: 'pattern',
          pattern: '[^\\w\\-]+'
        }
      },
      analyzer: {
        hyphen_text: {
          type: 'custom',
          tokenizer: 'hyphen_preserving',
          filter: ['lowercase']
        }
      }
    }
  } do
    mappings dynamic: 'false' do
      indexes :name, type: 'text', analyzer: 'english' do
        indexes :hyphen, type: 'text', analyzer: 'hyphen_text'
      end
      indexes :key, type: 'text', analyzer: 'english' do
        indexes :hyphen, type: 'text', analyzer: 'hyphen_text'
      end
      indexes :description, type: 'text', analyzer: 'english' do
        indexes :hyphen, type: 'text', analyzer: 'hyphen_text'
      end
      indexes :technology, type: 'keyword', normalizer: 'lowercase_normalizer'
      indexes :project_type_name, type: 'keyword'
      indexes :tissue, type: 'keyword', normalizer: 'lowercase_normalizer'
      indexes :organism_name, type: 'keyword'
      indexes :status_name, type: 'keyword'
      indexes :public, type: 'boolean'
      indexes :being_deleted, type: 'boolean'
      indexes :created_at, type: 'date'
      indexes :updated_at, type: 'date'
      indexes :nber_cols, type: 'integer'
      indexes :nber_rows, type: 'integer'
      indexes :nber_views, type: 'integer'
      indexes :nber_cloned, type: 'integer'
      indexes :disk_size, type: 'long'
      indexes :user_id, type: 'integer'
      indexes :owner_email, type: 'text' do
        indexes :raw, type: 'keyword', normalizer: 'lowercase_normalizer'
      end
      indexes :shared_user_ids, type: 'integer'
    end
  end

  # Scopes for filtering
  scope :public_projects, -> { where(public: true) }
  scope :recent, -> { order(created_at: :desc) }
  scope :by_organism, ->(organism_id) { where(organism_id: organism_id) if organism_id.present? }
  scope :by_technology, ->(technology) { where("technology ILIKE ?", "%#{technology}%") if technology.present? }
  scope :by_tissue, ->(tissue) { where("tissue ILIKE ?", "%#{tissue}%") if tissue.present? }
  scope :by_status, ->(status_id) { where(status_id: status_id) if status_id.present? }
  scope :not_deleted, -> { where(being_deleted: false) }

  # Picks the project used by the "Getting started" guided tour and browse-page demo row highlight.
  # Priority: GUIDED_TOUR_DEMO_PROJECT_ID, GUIDED_TOUR_DEMO_PROJECT_KEY, public ASAP48 when present,
  # known FCA/haltère keys, any public project whose key or name suggests FCA + haltère,
  # first public with a 2D embedding annot, then first public / any project (same as legacy seeds).
  def self.guided_tour_demo_project
    id_s = ENV["GUIDED_TOUR_DEMO_PROJECT_ID"].to_s.strip
    if id_s.match?(/\A\d+\z/) && id_s.to_i.positive?
      found = find_by(id: id_s.to_i)
      return found if found
    end

    key_s = ENV["GUIDED_TOUR_DEMO_PROJECT_KEY"].to_s.strip
    if key_s.present?
      found = find_by(key: key_s)
      return found if found
    end

    asap48 = public_projects.find_by(public_id: 48)
    return asap48 if asap48

    %w[fca_haltere FCA_haltere fca-haltere FCA-haltere].each do |k|
      p = public_projects.find_by(key: k)
      return p if p
    end

    fca_haltere_scope = public_projects.where(
      <<~SQL.squish,
        (projects.key ILIKE :haltere_ascii OR projects.name ILIKE :haltere_ascii
         OR projects.key ILIKE :haltere_utf8 OR projects.name ILIKE :haltere_utf8)
        AND (projects.key ILIKE :fca OR projects.name ILIKE :fca)
      SQL
      haltere_ascii: "%haltere%",
      haltere_utf8: "%haltère%",
      fca: "%fca%"
    )
    hit = fca_haltere_scope.order(:id).first
    return hit if hit

    embedded = public_projects
      .where(id: Annot.where(nber_rows: 2).select(:project_id))
      .order(:id)
      .first
    return embedded if embedded

    public_projects.order(:id).first || order(:id).first
  end

  KEY_ALPHABET = [*'0'..'9', *'a'..'z'].freeze
  KEY_LENGTH = 6

  # Random key in the project key format, from a cryptographically secure generator.
  def self.random_key
    Array.new(KEY_LENGTH) { KEY_ALPHABET[SecureRandom.random_number(KEY_ALPHABET.size)] }.join
  end

  # Generate a project key that is unique across all projects (filesystem paths and URLs rely on this).
  def self.generate_unique_key
    loop do
      key = random_key
      return key unless exists?(key: key)
    end
  end

  # Key for a new guest session (session[:sandbox]). A guest owns whatever carries their key: the
  # sandbox project of that key (ProjectAuthorization#owner?), uploads (Fu#project_key) and catalog
  # imports. A key already used by any of them would hand that data to the new guest, so it is skipped.
  def self.generate_unique_sandbox_key
    loop do
      key = random_key
      next if exists?(key: key)
      next if Fu.exists?(project_key: key)
      next if ExternalCatalogCandidate.ongoing_import_for_sandbox(key)

      return key
    end
  end

  # Canonical root of a clone lineage (+cloned_project_id+ chain). Used when creating a new clone.
  def self.root_project_id_for_clone_source(source)
    return nil unless source

    source.root_project_id.presence || source.id
  end

  # Strip trailing "cloned [n]" / "Clone [n]" suffixes used by ProjectCloneService.
  def self.base_name_without_clone_suffix(name)
    name.to_s.sub(/( cloned)+(?:\s*\[\d+\])?\s*$/i, '').sub(/( Clone)+(?:\s*\[\d+\])?\s*$/i, '').strip
  end

  ASAP_OLD_BASE_URL = 'https://asap-old.epfl.ch'
  LEGACY_ASAP_OLD_MAX_VERSION_ID = 3

  # Projects from ASAP v1 (version_id <= 3). Their data lives on asap-old in the v1 layout
  # (parsing/output.tab, no loom/h5ad); this instance only holds the project record, so the
  # UI redirects to asap-old and archive code must not treat them as missing data.
  def legacy_asap_old?
    version_id.present? && version_id.to_i <= LEGACY_ASAP_OLD_MAX_VERSION_ID
  end

  def asap_old_url
    "#{ASAP_OLD_BASE_URL}/projects/#{key}"
  end

  def older_than_latest_active_version?
    latest = Version.latest_active
    return false unless latest && version_id.present?

    version_id.to_i < latest.id
  end

  def exportable_loom_filepaths
    Annot.where(project_id: id, dim: 3, name: '/matrix')
         .where.not(filepath: nil)
         .distinct
         .pluck(:filepath)
         .grep(/\.loom\z/i)
         .sort
  end

  # Elasticsearch search functionality
  def self.search(query, filters = {})
    # Build the search query
    search_definition = {
      query: {
        bool: {
          must: [],
          filter: []
        }
      },
      sort: [],
      size: 20,
      from: 0
    }

    unless filters[:skip_aggregations]
      search_definition[:aggs] = {
        organisms: { terms: { field: 'organism_name', size: 500 } },
        project_types: { terms: { field: 'project_type_name', size: 100 } },
        tissues: { terms: { field: 'tissue', size: 2000 } },
        statuses: { terms: { field: 'status_name', size: 50 } }
      }
    else
      search_definition[:_source] = false
    end

    # Add pagination
    if filters[:page].present?
      page = filters[:page].to_i
      search_definition[:from] = (page - 1) * search_definition[:size]
    end

    # Text search: AND of whitespace-separated terms; hyphens stay in the term.
    if query.present?
      search_definition[:query][:bool][:must].concat(ProjectSearchQuery.must_clauses(query))
    end

    # Filters
    if filters[:organism_id].present?
      begin
        organism = Organism.find(filters[:organism_id])
        search_definition[:query][:bool][:filter] << {
          term: { organism_name: organism.name }
        }
      rescue ActiveRecord::RecordNotFound
        Rails.logger.warn "Organism with ID #{filters[:organism_id]} not found"
      end
    end

    if filters[:project_type_id].present?
      begin
        project_type = ProjectType.find(filters[:project_type_id])
        search_definition[:query][:bool][:filter] << {
          term: { project_type_name: project_type.name }
        }
      rescue ActiveRecord::RecordNotFound
        Rails.logger.warn "Project type with ID #{filters[:project_type_id]} not found"
      end
    end

    if filters[:tissue].present?
      search_definition[:query][:bool][:filter] << {
        term: { tissue: filters[:tissue] }
      }
    end

    if filters[:status_id].present?
      begin
        status = Status.find(filters[:status_id])
        search_definition[:query][:bool][:filter] << {
          term: { status_name: status.name }
        }
      rescue ActiveRecord::RecordNotFound
        Rails.logger.warn "Status with ID #{filters[:status_id]} not found"
      end
    end

    if filters[:current_user_id].present?
      case filters[:visibility]
      when 'public'
        search_definition[:query][:bool][:filter] << {
          term: { public: true }
        }
      when 'private'
        search_definition[:query][:bool][:filter] << {
          term: { public: false }
        }
      end
    end

    # Always filter out deleted projects
    search_definition[:query][:bool][:filter] << {
      term: { being_deleted: false }
    }

    # User permission filtering
    # - Admin: can see all projects (no filter)
    # - Logged in user: can see public projects OR owned projects OR shared projects
    # - Not logged in: can see only public projects
    unless filters[:is_admin]
      if filters[:current_user_id].present?
        # User is logged in - can see public, owned, or shared projects
        search_definition[:query][:bool][:filter] << {
          bool: {
            should: [
              { term: { public: true } },
              { term: { user_id: filters[:current_user_id] } },
              { terms: { shared_user_ids: [filters[:current_user_id]] } }
            ],
            minimum_should_match: 1
          }
        }
      else
        # Not logged in - can only see public projects
        search_definition[:query][:bool][:filter] << {
          term: { public: true }
        }
      end
    end

    # Sorting
    case filters[:sort]
    when 'name'
      search_definition[:sort] << { name: { order: 'asc' } }
    when 'created_at'
      search_definition[:sort] << { created_at: { order: 'desc' } }
    when 'updated_at'
      search_definition[:sort] << { updated_at: { order: 'desc' } }
    when 'views'
      search_definition[:sort] << { nber_views: { order: 'desc' } }
    else
      search_definition[:sort] << { created_at: { order: 'desc' } }
    end

    # Execute search
    begin
      result = __elasticsearch__.search(search_definition)
      result
    rescue => e
      Rails.logger.error "Elasticsearch search failed: #{e.message}"
      Rails.logger.error e.backtrace.join("\n")
      # Return empty result if Elasticsearch fails
      OpenStruct.new(
        records: [],
        response: { 'hits' => { 'total' => { 'value' => 0 } }, 'aggregations' => {} }
      )
    end
  end
  
  # Index data for Elasticsearch.
  # Technology and tissue are pulled from ComplianceMapping / ComplianceTermReplacement
  # records (the actively maintained resolved terms) rather than the legacy Project columns.
  def as_indexed_json(options = {})
    {
      name: respond_to?(:name) ? (name || '') : '',
      key: respond_to?(:key) ? (key || '') : '',
      description: respond_to?(:description) ? (description || '') : '',
      technology: compliance_term_names_for('technology'),
      project_type_name: project_type&.name || '',
      tissue: compliance_term_names_for('tissue'),
      organism_name: organism&.name || '',
      status_name: status&.name || '',
      public: respond_to?(:public) ? (public || false) : false,
      being_deleted: respond_to?(:being_deleted) ? (being_deleted || false) : false,
      created_at: respond_to?(:created_at) ? created_at : nil,
      updated_at: respond_to?(:updated_at) ? updated_at : nil,
      nber_cols: respond_to?(:nber_cols) ? (nber_cols || 0) : 0,
      nber_rows: respond_to?(:nber_rows) ? (nber_rows || 0) : 0,
      nber_views: respond_to?(:nber_views) ? (nber_views || 0) : 0,
      nber_cloned: respond_to?(:nber_cloned) ? (nber_cloned || 0) : 0,
      disk_size: respond_to?(:disk_size) ? (disk_size || 0) : 0,
      user_id: user_id,
      owner_email: user&.email || '',
      shared_user_ids: shares.pluck(:user_id).compact
    }
  end

  # Collect distinct term names for a given OntologyTermType name
  # (e.g. 'technology', 'tissue') by reading the Annot record whose name
  # matches the label_path (human-readable values, e.g. '/col_attrs/assay').
  # The Annot's list_cat_json contains the final distinct values in the loom.
  # Returns an array of strings suitable for Elasticsearch keyword fields.
  def compliance_term_names_for(ott_name)
    ott = OntologyTermType.find_by(name: ott_name)
    return [] unless ott

    annot_category_values_for(ott.label_path.presence || ott.term_path)
  end

  # Ontology term entries for UI popups (same shape as summary scFAIR metadata cards):
  # { label:, identifier:, url: }. Identifiers come from term_path; display names
  # prefer CellOntologyTerm, then the paired label_path value.
  def compliance_term_entries_for(ott_name, ontology_by_tag: nil)
    ott = OntologyTermType.find_by(name: ott_name)
    return technology_column_term_entries if ott.nil? && ott_name.to_s == 'technology'
    return [] unless ott

    label_path = ott.label_path.presence
    term_path = ott.term_path.presence
    labels = annot_category_values_for(label_path || term_path)
    identifiers =
      if term_path.present? && term_path != label_path
        annot_category_values_for(term_path, normalize: false)
      else
        []
      end

    ontology_by_tag ||= AsapData::OntologyIdentifierUrl.ontology_by_tag_index
    has_ontology_terms = identifiers.any? { |identifier| AsapData::OntologyIdentifierUrl.prefix_for(identifier).present? }
    if has_ontology_terms
      names_by_identifier = ontology_term_names_by_identifier(identifiers)
      paired_labels = labels.size == identifiers.size ? labels : []
      identifiers.filter_map.with_index do |identifier, index|
        ontology_term_entry(
          label: names_by_identifier[identifier].presence || paired_labels[index] || identifier,
          identifier: identifier,
          ontology_by_tag: ontology_by_tag
        )
      end
    elsif ott_name.to_s == 'technology'
      technology_column_term_entries
    else
      labels.filter_map do |label|
        ontology_term_entry(label: label, identifier: nil, ontology_by_tag: ontology_by_tag)
      end
    end
  end

  def technology_column_term_entries
    technology.to_s.split(',').map { |part| part.strip }.reject(&:blank?).uniq.map do |label|
      { label: label, identifier: nil, url: nil }
    end
  end

  # Distinct category values from the latest annot at +path+.
  # +normalize+ applies search-index cleanup (underscores to spaces); skip it
  # for ontology identifiers so CURIEs stay intact.
  def annot_category_values_for(path, normalize: true)
    return [] if path.blank?

    annot = if annots.loaded?
      annots.select { |a| a.name == path && a.latest_version }
            .max_by { |a| a.version_nber || 0 }
    else
      annots.where(name: path, latest_version: true)
            .order(version_nber: :desc)
            .first
    end
    return [] unless annot&.list_cat_json.present?

    parsed = JSON.parse(annot.list_cat_json)
    values = Array(parsed)
      .flat_map { |v| v.to_s.split(' || ') }
      .map { |v| v.strip }
      .reject(&:blank?)
    values = values.map { |v| normalize_term(v) }.reject(&:blank?) if normalize
    values.uniq
  rescue JSON::ParserError
    []
  end

  def ontology_term_names_by_identifier(identifiers)
    ids = Array(identifiers).map(&:to_s).reject(&:blank?).uniq
    return {} if ids.empty?

    CellOntologyTerm.with_active_cell_ontology
      .where(identifier: ids, original: true)
      .pluck(:identifier, :name)
      .to_h
  end

  def ontology_term_entry(label:, identifier:, ontology_by_tag:)
    label_s = label.to_s.strip
    identifier_s = identifier.to_s.strip.presence
    display = label_s.presence || identifier_s
    return nil if display.blank?

    ontology_identifier =
      if identifier_s.present? && AsapData::OntologyIdentifierUrl.prefix_for(identifier_s).present?
        identifier_s
      end
    {
      label: display,
      identifier: ontology_identifier,
      url: ontology_identifier.present? ? AsapData::OntologyIdentifierUrl.url_for(ontology_identifier, ontology_by_tag: ontology_by_tag) : nil
    }
  end

  # Normalize a term value for consistent indexing.
  # Replaces underscores with spaces so that legacy snake_case values
  # (e.g. "malpighian_tubule") align with compliance-fixed values
  # (e.g. "Malpighian tubule").
  # Discards purely numeric values (e.g. "0") that are data artifacts.
  def normalize_term(value)
    normalized = value.tr('_', ' ')
    return '' if normalized.match?(/\A\d+(\.\d+)?\z/)
    normalized
  end

  # Use the project key in all generated URLs (e.g. /projects/my_key instead of /projects/123).
  # The controller's set_project already resolves by key, numeric ID, or public_id.
  def to_param
    key.presence || id.to_s
  end

  # Instance methods
  
  def public_key
    return (self.public == true) ? ("ASAP" + self.public_id.to_s) : nil
  end

  def display_name
    name.presence || key.presence || "Project #{id}"
  end

  def version_for_catalog
    if version_id.present?
      version.presence || Version.find_by(id: version_id)
    else
      nil
    end
  end

  def asap_docker_image_for_catalog
    v = version_for_catalog
    v ? Basic.get_asap_docker(v) : nil
  end

  def catalog_steps
    v = version_for_catalog
    img = asap_docker_image_for_catalog
    return Step.none unless v && img

    Step.where(version_id: v.id, docker_image_id: img.id)
  end

  def catalog_std_methods(include_obsolete: false)
    v = version_for_catalog
    img = asap_docker_image_for_catalog
    return StdMethod.none unless v && img

    rel = StdMethod.where(version_id: v.id, docker_image_id: img.id)
    rel = rel.where(obsolete: false) unless include_obsolete
    rel
  end

  def broadcast(step_id)
    ProjectBroadcastJob.perform_later(id, step_id)
  end

  def storage_dir
    Pathname.new(ENV.fetch('USER_DATA_DIR')) + user_id.to_s + key
  end

  # Matches the idea in Basic.unarchive: directory must exist and have more than ~10KB of content.
  # An empty or placeholder directory is treated as missing so we still queue unarchive from S3.
  def filesystem_project_data_present?
    dir = storage_dir
    return false unless File.directory?(dir)

    du_line = `du -sk #{Shellwords.escape(dir.to_s)} 2>/dev/null`.strip
    kb = du_line.split(/\s+/, 2).first.to_i
    kb > 10
  end

  def filesystem_project_data_missing?
    !filesystem_project_data_present?
  end

  def archive_file_path
    Pathname.new("#{storage_dir}.tgz")
  end

  # True when missing local files likely mean data lives in S3/archive, not a brand-new project still being created.
  def archive_restore_expected?
    disk_size_archived.present? || (archive_file_path.exist? && archive_file_path.size.to_i.positive?)
  end

  # Like archive_restore_expected?, but when disk_size_archived is missing (projects archived
  # before archive! recorded it, or marked archived by restore/rescue paths that did not set it)
  # asks S3 whether the archive exists, and records its size so later checks stay local.
  # Without this, a missing size made archived projects look "never archived" and they were
  # downgraded to unarchived with no local files (see queue_unarchive_if_project_files_missing).
  def archive_restore_expected_or_on_s3!
    return true if archive_restore_expected?

    size = ProjectS3Archive.remote_archive_size(self)
    return false unless size

    update_archive_metadata!(disk_size_archived: size)
    true
  end

  def integration_in_progress?
    return false unless Basic.integration_project?(parsing_attrs_json)

    v = version
    return true unless v

    asap_docker_image = Basic.get_asap_docker(v)
    return true unless asap_docker_image

    parsing_step = Step.where(docker_image_id: asap_docker_image.id, version_id: version_id, name: 'parsing').first
    return true unless parsing_step

    project_step = ProjectStep.find_by(project_id: id, step_id: parsing_step.id)
    return true unless project_step

    [1, 2].include?(project_step.status_id)
  end

  def archived_on_s3?
    archive_status_id == 3
  end

  def being_archived?
    archive_status_id == 2
  end

  def being_unarchived?
    archive_status_id == 4
  end

  # Client-facing archive/unarchive state derived from the database and filesystem truth.
  # Used by the ProjectChannel initial snapshot and the unarchive_status polling
  # endpoint so pending overlays can recover when a one-shot ActionCable broadcast
  # is missed (e.g. the job finished before the browser subscribed).
  def unarchive_client_state
    case archive_status_id
    when 2
      'archiving'
    when 3
      'archived'
    when 4
      archive_file = archive_file_path
      archive_file.exist? && archive_file.size.to_i.positive? ? 'unpacking' : 'in_progress'
    else
      filesystem_project_data_present? ? 'completed' : 'archived'
    end
  end

  # UI: +archive_status_id+ is what jobs and Basic.unarchive use. Rows in +archive_statuses+ can have
  # mismatched +name+ / +icon_class+ after imports or legacy data; do not trust them for tooltips/icons.
  ARCHIVE_STATE_DISPLAY = {
    1 => { label: 'Unarchived', icon: 'fas fa-file' },
    2 => { label: 'Archiving', icon: 'fas fa-spinner fa-spin' },
    3 => { label: 'Archived', icon: 'fas fa-file-zipper' },
    4 => { label: 'Unarchiving', icon: 'fas fa-spinner fa-spin' }
  }.freeze
  ARCHIVE_METADATA_FIELDS = %w[archive_status_id disk_size_archive disk_size_archived].freeze

  def archive_status_label_for_display
    ARCHIVE_STATE_DISPLAY.dig(archive_status_id, :label) || archive_status&.display_name.presence || 'Unknown'
  end

  def archive_status_icon_class_for_display
    if ARCHIVE_STATE_DISPLAY.key?(archive_status_id)
      ARCHIVE_STATE_DISPLAY[archive_status_id][:icon]
    else
      archive_status&.icon_class
    end
  end

  # Canonical UI state for archive-related project availability.
  # Keeps true archive states separate from plain filesystem drift/missing data.
  def archive_availability_state
    return :archiving if archive_status_id == 2
    return :unarchiving if archive_status_id == 4
    return :archived if archive_status_id == 3
    return :archived if filesystem_project_data_missing? && archive_restore_expected?
    return :missing if filesystem_project_data_missing?

    :available
  end

  # Update archive bookkeeping fields without bumping updated_at.
  # This keeps "last updated" semantics tied to meaningful project content changes.
  def update_archive_metadata!(attrs)
    attrs = attrs.to_h.stringify_keys
    invalid_keys = attrs.keys - ARCHIVE_METADATA_FIELDS
    if invalid_keys.any?
      raise ArgumentError, "Unsupported archive metadata fields: #{invalid_keys.join(', ')}"
    end

    update_columns(attrs)
  end

  # When DB state does not match the local USER_DATA_DIR tree (e.g. DB from production but files from dev,
  # or the opposite), align archive_status with whether the project directory exists.
  # Does not run when archive_status_id is 2 (being archived) or 4 (being unarchived); those are handled
  # by archive/unarchive jobs and projects:rescue_archive_states.
  def reconcile_archive_status_with_filesystem!
    with_lock do
      reload
      return false if [2, 4].include?(archive_status_id)
      return false if legacy_asap_old? # no data on this instance by design (see #legacy_asap_old?)

      data_present = filesystem_project_data_present?
      effective_unarchived = archive_status_id.nil? || archive_status_id == 1

      if data_present && archived_on_s3?
        Rails.logger.info(
          "[Project#reconcile_archive_status_with_filesystem!] Project #{id} (#{key}): folder present but status was archived; setting unarchived"
        )
        update_archive_metadata!(archive_status_id: 1, disk_size_archived: nil)
        true
      elsif !data_present && effective_unarchived && archive_restore_expected_or_on_s3!
        Rails.logger.info(
          "[Project#reconcile_archive_status_with_filesystem!] Project #{id} (#{key}): project data missing or empty but status was unarchived; setting archived"
        )
        update_archive_metadata!(archive_status_id: 3)
        true
      else
        false
      end
    end
  end

  def queue_unarchive_if_needed!
    with_lock do
      reload
      effective_unarchived = archive_status_id.nil? || archive_status_id == 1
      if effective_unarchived && disk_size_archived.present? && filesystem_project_data_missing?
        update_archive_metadata!(archive_status_id: 3)
      end

      if being_unarchived?
        stale_unarchive = updated_at.present? && updated_at < 15.minutes.ago
        return false unless stale_unarchive
        update_archive_metadata!(archive_status_id: 3)
      end

      return false unless archived_on_s3?

      update_archive_metadata!(archive_status_id: 4)
      ProjectUnarchiveJob.perform_later(id)
      true
    end
  end

  def integrate
    logger = Rails.logger
    v = self.version
    unless v
      logger.error("[Project#integrate] Project #{self.id} has no version")
      return
    end

    h_env = Basic.safe_parse_json(v.env_json, {})
    asap_docker_image = Basic.get_asap_docker(v)
    unless asap_docker_image
      logger.error("[Project#integrate] Could not find ASAP docker image for version #{v.id}")
      return
    end

    parsing_step = Step.where(docker_image_id: asap_docker_image.id, version_id: version_id, name: 'parsing').first
    unless parsing_step
      logger.error("[Project#integrate] Could not find parsing step for docker image #{asap_docker_image.id}")
      return
    end

    parsing_std_method = StdMethod.where(docker_image_id: asap_docker_image.id, version_id: version_id, name: 'integration').first

    project_step = ProjectStep.find_or_create_by(project_id: self.id, step_id: parsing_step.id)

    start_time = Time.now

    user_data_dir = ENV.fetch('USER_DATA_DIR')
    project_dir = Pathname.new(user_data_dir) + self.user_id.to_s + self.key
    tmp_dir = project_dir + 'parsing'
    FileUtils.mkdir_p(tmp_dir, mode: 0777) unless File.exist?(tmp_dir)
    begin
      FileUtils.chmod(0777, tmp_dir)
    rescue => e
      logger.warn("[Project#integrate] Could not set permissions on #{tmp_dir}: #{e.message}")
    end

    # Update project step and project status to waiting
    project_step.update(status_id: 1)
    self.update(status_id: 1)

    # Build command hash matching the format used by ProjectParsingJob
    asap_instance_name = ENV.fetch('ASAP_INSTANCE_NAME', 'asap_dev')
    h_env_docker_image = h_env['docker_images']['asap_run']
    image_name = DockerImage.runtime_ref_for(h_env_docker_image)
    docker_build = DockerBuild.find_or_create_for_image_ref!(image_name)

    h_cmd = {
      'host_name' => 'localhost',
      'container_name' => asap_instance_name + "_temp_#{self.id}",
      'docker_call' => h_env_docker_image['call'].gsub(/\#image_name/, image_name),
      'program' => "rails integrate[#{self.key}]",
      'opts' => [],
      'args' => []
    }

    h_outputs = {
      output_matrix: { "parsing/output.loom" => { types: ["num_matrix"], dataset: "matrix", row_filter: nil, col_filter: nil } },
      output_json: { "parsing/output.json" => { types: ["json_file"] } }
    }

    h_run = {
      project_id: self.id,
      step_id: parsing_step.id,
      std_method_id: parsing_std_method&.id,
      status_id: 1,
      num: 1,
      user_id: self.user_id,
      command_json: h_cmd.to_json,
      docker_build_id: docker_build.id,
      attrs_json: self.parsing_attrs_json,
      output_json: h_outputs.to_json,
      submitted_at: start_time,
      async: true
    }

    run = Run.where(project_id: self.id, step_id: parsing_step.id).first
    if run
      run.update(h_run)
    else
      run = Run.create(h_run)
    end

    # Update container_name with actual run ID
    h_cmd['container_name'] = asap_instance_name + "_" + run.id.to_s
    run.update(command_json: h_cmd.to_json)

    # Update project step details
    h_project_step = Basic.get_project_step_details(self, parsing_step.id)
    project_step.update(h_project_step)

    # Execute run through SLURM
    logger.info("[Project#integrate] Executing Run##{run.id} through SLURM via exec_run")
    Basic.exec_run(logger, run)

    logger.info("[Project#integrate] Integration Run##{run.id} queued for execution")
  end
  
  def is_public?
    public?
  end

  def publishing?
    being_published == true
  end

  def publication_lock_active?
    public? && public_at.present?
  end

  # Publication pipeline steps shown on the settings page (publication_progress['step']).
  PUBLICATION_STEPS = [
    { key: 'queued', label: 'Queued' },
    { key: 'checksum', label: 'Input checksum' },
    { key: 'export', label: 'H5AD export' },
    { key: 'validation', label: 'scFAIR validation' },
    { key: 'publish', label: 'Publish' }
  ].freeze

  def start_publishing!
    update!(
      being_published: true,
      publication_error: nil,
      publication_progress: publication_progress_entry(
        step: 'queued', progress: 2, message: 'Waiting for a worker to start the publication'
      )
    )
    broadcast_publication_state
  end

  # Records the current publication step and broadcasts it. Written only while the project is
  # still being published, so a job cannot resurrect progress after a cancel or abort.
  def report_publication_progress!(step:, progress:, message:, current: nil, total: nil)
    entry = publication_progress_entry(step: step, progress: progress, message: message, current: current, total: total)
    updated = Project.where(id: id, being_published: true).update_all(publication_progress: entry)
    return false if updated.zero?

    self[:publication_progress] = entry
    clear_attribute_changes([:publication_progress])
    broadcast_publication_state
    true
  end

  def finalize_publication!
    if public_id.nil?
      self.public_id = (Project.maximum(:public_id) || 0) + 1
    end
    self.public = true
    self.public_at = Time.current
    self.being_published = false
    self.publication_error = nil
    self.publication_progress = nil
    save!
    broadcast_publication_state(finished: 'public')
  end

  def abort_publishing!(reason:)
    update!(
      being_published: false,
      public: false,
      publication_error: reason.to_s.presence,
      publication_progress: nil
    )
    broadcast_publication_state(finished: 'aborted')
  end

  def cancel_publishing!
    update!(being_published: false, publication_error: nil, publication_progress: nil)
    broadcast_publication_state(finished: 'cancelled')
  end

  # Publication state for the settings page (initial render, status endpoint, broadcasts).
  def publication_client_state
    {
      being_published: publishing?,
      public: public?,
      public_id: public_id,
      error: publication_error,
      progress: publication_progress,
      steps: PUBLICATION_STEPS
    }
  end

  def broadcast_publication_state(finished: nil)
    ActionCable.server.broadcast(
      "project_#{id}",
      {
        project_id: id,
        event: 'publication_progress',
        publication: publication_client_state.merge(finished: finished).compact
      }
    )
  rescue StandardError => e
    Rails.logger.warn("[Project] publication broadcast failed project=#{key}: #{e.class}: #{e.message}")
  end

  def publication_progress_entry(step:, progress:, message:, current: nil, total: nil)
    {
      'step' => step.to_s,
      'progress' => progress.to_f.clamp(0, 100).round(1),
      'message' => message.to_s,
      'current' => current,
      'total' => total,
      'updated_at' => Time.current.iso8601
    }.compact
  end
  private :publication_progress_entry

  def locked_from_publication?(record_or_time)
    return false unless publication_lock_active?

    created_at_value = if record_or_time.respond_to?(:created_at)
      record_or_time.created_at
    else
      record_or_time
    end
    return false if created_at_value.blank?

    created_at_value < public_at
  end
  
  def cell_count
    respond_to?(:nber_cols) ? (nber_cols || 0) : 0
  end
  
  def gene_count
    respond_to?(:nber_rows) ? (nber_rows || 0) : 0
  end
  
  def view_count
    respond_to?(:nber_views) ? (nber_views || 0) : 0
  end
  
  def clone_count
    respond_to?(:nber_cloned) ? (nber_cloned || 0) : 0
  end
  
  def technology_display
    terms = compliance_term_names_for('technology')
    terms.any? ? terms.join(', ') : "Unknown"
  end

  def tissue_display
    terms = compliance_term_names_for('tissue')
    terms.any? ? terms.join(', ') : "Unknown"
  end
  
  def organism_display
    organism&.name || "Unknown"
  end
  
  def status_display
    status&.name || "Unknown"
  end
  
  def created_date
    created_at&.strftime("%B %d, %Y") || "Unknown"
  end
  
  def updated_date
    updated_at&.strftime("%B %d, %Y") || "Unknown"
  end
  
  def disk_size_mb
    return 0 unless disk_size
    (disk_size / 1024.0 / 1024.0).round(2)
  end
  
  def landing_page_data
    return {} unless landing_page_json.present?
    JSON.parse(landing_page_json) rescue {}
  end
  
  def parse_files(h_data = {})
    # Enqueue the parsing job using ActiveJob
    # The Run object (created by ProjectParsingJob) tracks execution status
    # No need for a separate Job object
    ProjectParsingJob.perform_later(id, h_data)
  end
  
  # Check if this is a single-cell transcriptomics project
  def single_cell?
    return false unless project_type.present?
    project_type.name&.downcase&.include?('single') || 
      project_type.tag&.downcase&.include?('single') ||
      project_type_id == 1  # ID 1 is Single-cell transcriptomics
  end

  def sc_like?
    return false unless project_type

    project_type.sc_like?
  end

  # Infer spat / atac / multi from assay ontology terms (or labels) already
  # stored on the project (Annots and/or CXG field_values).
  # Returns the ProjectType tag, or nil when assay metadata does not match.
  def inferred_project_type_tag_from_assay
    Scfair::AssayProjectTypeHelper.tag_for(field_values: assay_field_values_for_type_inference)
  end

  # Assign project_type from assay metadata.
  # By default only fills a blank type. Catalog import may also replace a
  # generic `sc` default once assay Annots exist.
  def apply_project_type_from_assay_metadata!(only_if_blank: true, replace_sc_default: false)
    current_tag = project_type&.tag.to_s
    if project_type_id.present?
      allowed_replace = replace_sc_default && current_tag == 'sc'
      return false unless allowed_replace || !only_if_blank
    end

    tag = inferred_project_type_tag_from_assay
    return false if tag.blank?

    ptype = ProjectType.ensure_for_tag!(tag)
    if ptype.nil?
      Rails.logger.warn("[Project] No ProjectType for inferred assay tag=#{tag} project=#{key}")
      return false
    end
    return false if project_type_id == ptype.id

    update!(project_type_id: ptype.id)
    self.project_type = ptype
    Rails.logger.info("[Project] Set project_type=#{tag} from assay metadata project=#{key}")
    true
  end

  def assay_field_values_for_type_inference
    values = {}
    stored = cxg_validation_result
    stored_values = stored && (stored['field_values'] || stored[:field_values])
    values.merge!(stored_values.transform_keys(&:to_s)) if stored_values.is_a?(Hash)

    {
      '/col_attrs/assay_ontology_term_id' => annot_category_values_for('/col_attrs/assay_ontology_term_id', normalize: false),
      'obs/assay_ontology_term_id' => annot_category_values_for('obs/assay_ontology_term_id', normalize: false),
      '/col_attrs/assay' => annot_category_values_for('/col_attrs/assay', normalize: false),
      'obs/assay' => annot_category_values_for('obs/assay', normalize: false)
    }.each do |path, cats|
      values[path] = cats if cats.any?
    end

    values
  end

  # Check if the project passes all compliance schemas that gate publishing
  # Returns true if validation has been run and passed, or if no compliance is required
  def compliance_valid?
    return true unless compliance_requires_public?

    validation = cxg_validation_result
    return false unless validation.present?
    validation['valid'] == true || validation[:valid] == true
  end

  def compliance_requires_public?
    compliance_schemas.any?(&:requires_public?)
  end

  # Get the active ComplianceSchema records for this project's type.
  # Returns an array of ComplianceSchema AR objects.
  # Views that expect a hash can call .to_config_hash on each record.
  def compliance_schemas
    tag = project_type&.tag
    return ComplianceSchema.none if tag.blank?
    ComplianceSchema.active.for_project_type(tag)
  end

  # Get the CXG validation result
  # Checks multiple storage locations in order of preference
  def cxg_validation_result
    # Try project directory first (primary storage)
    if respond_to?(:key) && respond_to?(:user_id) && key.present? && user_id.present?
      project_validation_path = File.join(
        ENV.fetch('USER_DATA_DIR', '/data/asap2/projects'),
        user_id.to_s,
        key,
        'cxg_validation_result.json'
      )
      
      if File.exist?(project_validation_path)
        begin
          return JSON.parse(File.read(project_validation_path))
        rescue JSON::ParserError => e
          Rails.logger.warn("[Project] Could not parse validation result: #{e.message}")
        end
      end
    end
    
    # Fall back to fu upload directories (global staging or project/fus/<fu_id>)
    Fu.where(project_id: id).find_each do |fu|
      validation_path = File.join(fu.upload_dir.to_s, 'cxg_validation_result.json')
      next unless File.exist?(validation_path)

      begin
        return JSON.parse(File.read(validation_path))
      rescue JSON::ParserError => e
        Rails.logger.warn("[Project] Could not parse validation result: #{e.message}")
      end
    end

    nil
  end

  # Check if the project can be made public
  # Returns [can_publish, reason] tuple
  def can_be_public?
    unless compliance_valid?
      validation = cxg_validation_result
      schema_name = validation&.dig('schema_name') || compliance_schemas.first&.name || 'compliance'
      if validation.nil?
        return [false, "#{schema_name} check has not been run. Please validate your project before making it public."]
      else
        error_count = validation['errors_count'] || validation['errors']&.count || 0
        return [false, "Project does not pass #{schema_name}. Validation found #{error_count} error(s). Please fix the errors and re-validate before making it public."]
      end
    end
    [true, nil]
  end

  def from_scfair_validation?
    project_origin&.name == ProjectOrigin::SCFAIR_VALIDATION
  end

  def from_integration?
    project_origin&.name == ProjectOrigin::INTEGRATION
  end

  def from_clone?
    project_origin&.name == ProjectOrigin::CLONE
  end

  def from_upload?
    project_origin&.name == ProjectOrigin::UPLOAD
  end

  def compliance_validation_run?
    return true if cxg_validation_result.present?
    ComplianceValidation.for_project(id).exists?
  end

  # Ensure ProjectStep records exist for all steps associated with this project's docker image
  # Called lazily when needed for display (show, step_results, refresh_steps_panel)
  # Only creates ProjectStep records for steps that match the project's project type
  def ensure_project_steps
    # Clone job owns project_steps until being_cloned clears; creating stubs here races
    # with ProjectCloneService#copy_project_steps on (project_id, step_id).
    return if being_cloned

    asap_docker_image = Basic.get_asap_docker(version)
    return unless asap_docker_image
    
    Step.where(docker_image_id: asap_docker_image.id, version_id: version_id).find_each do |step|
      # Filter by project type if project has a project type
      if project_type
        step_attrs = Basic.safe_parse_json(step.attrs_json, {})
        project_types = step_attrs['project_types']
        
        # If project_types is specified and not empty, check if it includes this project's type
        if project_types.present? && project_types.any?
          project_type_name = project_type.name
          project_type_tag = project_type.tag
          next unless project_types.include?(project_type_name) || (project_type_tag.present? && project_types.include?(project_type_tag))
        end
        # If project_types is empty or missing, include the step (backward compatibility)
      end
      
      project_step = ProjectStep.find_by(project_id: id, step_id: step.id)
      unless project_step
        ProjectStep.create(
          project_id: id,
          step_id: step.id,
          status_id: (step.name == 'parsing') ? 1 : nil
        )
      end
    end
  end

  private

  def ensure_default_project_origin
    return if project_origin_id.present?

    self.project_origin_id = ProjectOrigin.id_for(ProjectOrigin::UPLOAD)
  end

  def purge_fus_for_project_destroy!
    Fu.where(project_id: id).delete_all
  end

  def kill_active_runs_for_project_destroy!
    Basic.kill_all_runs(self)
  rescue StandardError => e
    Rails.logger.warn(
      "[Project#kill_active_runs_for_project_destroy!] project_id=#{id} key=#{key.inspect}: " \
      "#{e.class} - #{e.message}"
    )
  end

  def remove_project_filesystem_after_destroy!
    return if key.blank?

    root = Pathname.new(ENV["USER_DATA_DIR"] || Rails.root.join('storage', 'user_data').to_s).cleanpath
    project_dir = data_dir.cleanpath
    archive_file = Pathname.new("#{project_dir}.tgz")

    # Only delete a project-scoped path under USER_DATA_DIR (never the root itself).
    unless project_dir.to_s.start_with?("#{root}/") && project_dir.basename.to_s == key
      Rails.logger.error(
        "[Project#remove_project_filesystem_after_destroy!] refused unsafe path " \
        "project_id=#{id} key=#{key.inspect} path=#{project_dir}"
      )
      return
    end

    if File.exist?(project_dir.to_s)
      FileUtils.rm_rf(project_dir.to_s)
      Rails.logger.info(
        "[Project#remove_project_filesystem_after_destroy!] removed #{project_dir} " \
        "(project_id=#{id} key=#{key})"
      )
    end

    if File.exist?(archive_file.to_s)
      FileUtils.rm_f(archive_file.to_s)
      Rails.logger.info(
        "[Project#remove_project_filesystem_after_destroy!] removed #{archive_file} " \
        "(project_id=#{id} key=#{key})"
      )
    end
  rescue StandardError => e
    Rails.logger.error(
      "[Project#remove_project_filesystem_after_destroy!] project_id=#{id} key=#{key.inspect} " \
      "error=#{e.class}: #{e.message}"
    )
    raise
  end

  def sanitize_non_raw_text_parsing_attrs!
    return if parsing_attrs_json.blank?

    attrs =
      begin
        parsed = JSON.parse(parsing_attrs_json)
        parsed.is_a?(Hash) ? parsed : {}
      rescue JSON::ParserError
        {}
      end
    return if attrs.empty?

    file_type = attrs['file_type'].to_s
    return if file_type.blank?

    format = FileFormat.find_by(name: file_type) || FileFormat.find_by(name: file_type.upcase)
    is_raw_text = (file_type == 'RAW_TEXT') || (format && format.child_format == 'RAW_TEXT')
    return if is_raw_text

    attrs.delete('delimiter')
    attrs.delete('gene_name_col')
    attrs.delete('has_header')
    self.parsing_attrs_json = attrs.to_json
  end
end
