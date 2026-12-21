# frozen_string_literal: true

require 'uri'
require 'open3'
require 'zlib'
require 'csv'
require 'fileutils'
require 'digest'

module ExternalCatalog
  # Sequential import of one catalog entry into ASAP:
  # download → preparse → (content-sha256+preparsing link or create project) → Provider label →
  # parse → (sc) analysis_pipeline → loom scFAIR validate → chunked h5ad export →
  # h5ad scFAIR validate → publish → archive (unless SKIP_ARCHIVE).
  # scFAIR gates always fail on errors; warnings fail unless allow_scfair_warnings.
  # Bulk: parse → ensure_h5ad_exports → publish → archive.
  class ProjectImporter
    RAW_SEL = '/raw/X'
    DEFAULT_PARSE_TIMEOUT_SEC = 6 * 60 * 60
    POLL_INTERVAL_SEC = 15
    DEFAULT_H5AD_CHUNK_CELLS = 2048
    LOOM_REL = 'parsing/output.loom'
    CHUNKED_H5AD_SCRIPT = '/srv/loom_to_h5ad_chunked.v8.py'
    PREPARSING_FINGERPRINT_KEYS = %w[file_type sel_name delimiter gene_name_col has_header].freeze
    LANDING_CHECKPOINT_TITLE_SUFFIX = ' colored by cell type with labels'
    LEGACY_LANDING_CHECKPOINT_TITLES = [
      'Landing page',
      'Scatter plot colored by cell type metadata with labels',
      'UMAP colored by cell type metadata with labels',
      't-SNE colored by cell type metadata with labels',
      'PCA colored by cell type metadata with labels',
      "Scatter plot#{LANDING_CHECKPOINT_TITLE_SUFFIX}"
    ].freeze
    EMBEDDING_METHOD_LABELS = {
      umap: 'UMAP',
      tsne: 't-SNE',
      pca: 'PCA',
      spatial: 'Spatial'
    }.freeze
    # Spatial first when present, then UMAP, t-SNE, PCA, else the first 2D embedding.
    PREFERRED_EMBEDDING_METHODS = %i[spatial umap tsne pca].freeze

    # Providers whose catalog entries are one dataset per file: importing them never asks how many datasets
    # their file holds (several matrices of one H5AD still go to the form).
    SINGLE_DATASET_SOURCES = %w[cellxgene ebi_sc broad_scp matkp hca hubmap allen_abc bgee].freeze

    class Error < StandardError; end
    class SkipEntry < StandardError; end

    # Raised (only when the importer was built with ask_user_choice: true) once the file is downloaded and
    # preparsed, when the import needs the user: species missing from the catalog or not in ASAP (reason
    # :organism), several H5AD matrices without /raw/X (:matrix), a text matrix whose delimiter / gene column /
    # header must be checked (:text), several archive members (:archive) or datasets (:dataset), or an archive /
    # H5AD / RDS whose number of datasets is not known (:unknown_datasets). The download
    # is kept (fu): the user continues in the project form, and complete_form_import finishes the import.
    class NeedsUserChoice < StandardError
      attr_reader :reason, :fu, :organism_id, :suggested_organism_id, :suggestion, :tax_id, :organism_label

      def initialize(message, reason:, fu: nil, organism_id: nil, suggested_organism_id: nil, suggestion: nil,
                     tax_id: nil, organism_label: nil)
        @reason = reason.to_sym
        @fu = fu
        @organism_id = organism_id
        @suggested_organism_id = suggested_organism_id
        @suggestion = suggestion
        @tax_id = tax_id.to_i.positive? ? tax_id.to_i : nil
        @organism_label = organism_label.presence
        super(message)
      end

      def with(**attrs)
        self.class.new(
          message,
          **{ reason: reason, fu: fu, organism_id: organism_id, suggested_organism_id: suggested_organism_id,
              suggestion: suggestion, tax_id: tax_id, organism_label: organism_label }.merge(attrs)
        )
      end
    end

    # Ensembl gene id prefixes (and model-organism ids) -> NCBI taxonomy id, to suggest the species of a
    # file whose metadata does not give it.
    GENE_ID_PREFIX_TAX = [
      [/\AENSMUSG\d/, 10_090], [/\AENSRNOG\d/, 10_116], [/\AENSDARG\d/, 7955], [/\AENSGALG\d/, 9031],
      [/\AENSSSCG\d/, 9823], [/\AENSBTAG\d/, 9913], [/\AENSMMUG\d/, 9544], [/\AENSCAFG\d/, 9615],
      [/\AENSXETG\d/, 8364], [/\AENSG\d/, 9606], [/\AFBgn\d/, 7227], [/\AWBGene\d/, 6239]
    ].freeze

    # /uns keys of an H5AD (CELLxGENE schema) read to suggest the species.
    H5AD_UNS_ORGANISM_TERM = '/uns/organism_ontology_term_id'
    H5AD_UNS_ORGANISM = '/uns/organism'
    H5AD_UNS_ORGANISM_PY = <<~'PYTHON'
      import h5py, json, sys

      def scalar(f, key):
          if key not in f:
              return None
          item = f[key]
          if not isinstance(item, h5py.Dataset):
              return None
          value = item[()]
          if hasattr(value, "shape") and getattr(value, "shape", ()) != ():
              value = value.ravel()[0] if value.size else None
          if isinstance(value, bytes):
              value = value.decode("utf-8", "replace")
          return None if value is None else str(value).strip()

      with h5py.File(sys.argv[1], "r") as f:
          print(json.dumps({
              "organism_ontology_term_id": scalar(f, "uns/organism_ontology_term_id"),
              "organism": scalar(f, "uns/organism"),
          }))
    PYTHON
    H5AD_UNS_READ_TIMEOUT_SECONDS = 60

    def initialize(
      user:,
      version:,
      logger: Rails.logger,
      dry_run: false,
      skip_archive: false,
      skip_publish: false,
      strict: false,
      allow_scfair_warnings: false,
      parse_timeout_sec: nil,
      archiver: nil,
      sandbox: false,
      sandbox_key: nil,
      progress_candidate_id: nil,
      ask_user_choice: false
    )
      @user = user
      @version = version
      @logger = logger
      @dry_run = dry_run
      @skip_archive = skip_archive
      @skip_publish = skip_publish
      @strict = strict
      @allow_scfair_warnings = allow_scfair_warnings
      @parse_timeout_sec = (parse_timeout_sec || ENV.fetch('PARSE_TIMEOUT_SEC', DEFAULT_PARSE_TIMEOUT_SEC)).to_i
      @archiver = archiver
      @sandbox = ActiveModel::Type::Boolean.new.cast(sandbox)
      @sandbox_key = sandbox_key.to_s.strip.presence
      @progress_candidate_id = progress_candidate_id
      # UI imports stop for the project form (NeedsUserChoice) instead of guessing or skipping; batch
      # imports use the recommended matrix and skip entries without a species in ASAP.
      @ask_user_choice = ask_user_choice
      @last_pipeline_status = ExternalCatalog::ImportSuccessRegistry.empty_status
      raise Error, 'sandbox_key required for sandbox import' if @sandbox && @sandbox_key.blank?

      @formats_by_name = FileFormat.all.index_by(&:name)
      @sc_type = ProjectType.find_by(tag: 'sc') || ProjectType.find_by('name ILIKE ?', '%single%')
      @bulk_type = ProjectType.find_by(tag: 'bulk') || ProjectType.find_by('name ILIKE ?', '%bulk%')
      raise Error, 'Single-cell project type not found' unless @sc_type
      raise Error, 'Bulk project type not found' unless @bulk_type
    end

    def import_many(entries)
      results = { ok: [], skipped: [], failed: [] }
      entries.each do |entry|
        begin
          project = import_one(entry)
          if project == :dry_run
            results[:skipped] << { entry: entry, reason: 'dry_run' }
          elsif project
            results[:ok] << { entry: entry, project: project }
          else
            results[:skipped] << { entry: entry, reason: 'no_project' }
          end
        rescue SkipEntry => e
          @logger.warn("[ExternalCatalog] skip #{entry.source}/#{entry.external_id}: #{e.message}")
          results[:skipped] << { entry: entry, reason: e.message }
          raise if @strict
        rescue StandardError => e
          @logger.error("[ExternalCatalog] fail #{entry.source}/#{entry.external_id}: #{e.class} #{e.message}")
          @logger.error(e.backtrace.first(20).join("\n")) if e.backtrace
          results[:failed] << { entry: entry, error: e }
          raise if @strict
        end
      end
      results
    end

    def import_one(entry, on_project_ready: nil)
      @downloaded_fu = nil
      @logger.info(
        "[ExternalCatalog] start source=#{entry.source} id=#{entry.external_id} " \
        "title=#{entry.title.inspect} format=#{entry.format_kind} url=#{entry.url}"
      )

      provider = ensure_provider!(entry)
      if !@sandbox && already_imported?(provider, entry.external_id)
        raise SkipEntry, "already imported provider=#{provider.name} key=#{entry.external_id}"
      end

      organism_question = nil
      organism =
        begin
          resolve_organism!(entry)
        rescue NeedsUserChoice => e
          # Asked once downloaded and preparsed, with the species found in the file as default.
          raise if @dry_run

          organism_question = e
          nil
        end
      if @dry_run
        @logger.info(
          "[ExternalCatalog][dry-run] would import #{entry.source}/#{entry.external_id} " \
          "organism_id=#{organism.id} tax_id=#{entry.tax_id} type=#{entry.project_type_tag} " \
          "dois=#{entry.normalized_dois.inspect} pmids=#{entry.normalized_pmids.inspect} " \
          "identifiers=#{entry.normalized_identifiers.inspect}"
        )
        return :dry_run
      end

      @last_import_outcome = nil
      reset_pipeline_status!
      report_progress!(step: 'downloading')
      fu = download_and_preparse!(entry, organism)
      if organism.nil?
        suggested_id, suggestion = suggest_organism_for(fu, entry)
        raise organism_question.with(fu: fu, suggested_organism_id: suggested_id, suggestion: suggestion)
      end
      if @ask_user_choice && user_text_matrix?(fu, entry)
        raise NeedsUserChoice.new(
          "Text matrix Fu##{fu.id}: waiting for its parsing parameters", reason: :text, fu: fu, organism_id: organism.id
        )
      end
      if dataset_count_unknown?(entry)
        message = "#{entry.filename}: number of datasets not known (#{entry.n_datasets.inspect}): waiting for a choice"
        if @ask_user_choice
          raise NeedsUserChoice.new(message, reason: :unknown_datasets, fu: fu, organism_id: organism.id)
        end

        raise SkipEntry, message
      end
      report_progress!(step: 'preparsing')
      sel_name, dims, file_type = choose_matrix_selection!(fu, organism)
      parsing_attrs = build_parsing_attrs(entry, sel_name, dims, file_type)
      preparsing_fp = preparsing_fingerprint(parsing_attrs)
      content_sha = InputFileSha256.ensure_for_fu!(fu)
      existing = @sandbox ? nil : find_live_project_by_content_and_preparsing(content_sha, preparsing_fp)
      if existing
        @logger.info(
          "[ExternalCatalog] content+preparsing match source=#{entry.source}/#{entry.external_id} " \
          "sha=#{content_sha} fp=#{preparsing_fp} -> existing project_id=#{existing.id} key=#{existing.key}; " \
          'linking provider instead of creating a new project'
        )
        report_progress!(step: 'linking_project')
        link_existing_project!(existing, entry, provider)
        discard_unused_fu!(fu)
        @last_import_outcome = :linked
        on_project_ready&.call(existing, :linked)
        report_progress!(step: 'opening', project_key: existing.key)
        return existing
      end

      report_progress!(step: 'creating_project')
      project = create_project!(entry, fu, organism, parsing_attrs, preparsing_fp)
      finish_created_project!(entry, project, provider, on_project_ready: on_project_ready)
    rescue NeedsUserChoice
      raise
    rescue StandardError
      discard_failed_download!
      raise
    end

    # The user continued a paused UI import (NeedsUserChoice) in the project form, which created +project+
    # from the kept download with the parsing parameters chosen there (and queued its parsing): attach the
    # catalog metadata and run the rest of the import on it.
    def complete_form_import(entry, project, on_project_ready: nil)
      @logger.info(
        "[ExternalCatalog] completing form import source=#{entry.source} id=#{entry.external_id} " \
        "project_id=#{project.id} key=#{project.key}"
      )
      @last_import_outcome = nil
      reset_pipeline_status!
      provider = ensure_provider!(entry)
      attrs = {}
      attrs[:description] = project_import_description(entry) if project.description.blank?
      if project.input_preparsing_fingerprint.blank?
        attrs[:input_preparsing_fingerprint] =
          preparsing_fingerprint(Basic.safe_parse_json(project.parsing_attrs_json, {}))
      end
      project.update_columns(attrs) if attrs.any?
      finish_created_project!(entry, project, provider, on_project_ready: on_project_ready)
    end

    # Parsing attributes of a project form submission, hashed like an import's (content match of later imports).
    def self.preparsing_fingerprint(attrs)
      h = attrs.is_a?(Hash) ? attrs.deep_stringify_keys : {}
      h['sel_name'] ||= h['sel'] if h['sel'].present?
      h['has_header'] = %w[1 true].include?(h['has_header'].to_s) ? '1' : '0' if h.key?('has_header')
      payload = PREPARSING_FINGERPRINT_KEYS.index_with { |k| h[k].nil? ? nil : h[k].to_s }
      Digest::SHA256.hexdigest(payload.to_json)
    end

    private

    def finish_created_project!(entry, project, provider, on_project_ready: nil)
      attach_project_collection!(project, entry)
      attach_provider_label!(project, provider, entry)
      # parse_files has already been queued inside create_project!; notify so the UI can open analysis.
      on_project_ready&.call(project, :created)
      report_progress!(step: 'opening', project_key: project.key)
      wait_for_parse!(project)
      mark_pipeline!(parsed: true)
      attach_reference_metadata!(project, entry)
      project.reload
      umap_result = SpatialUmapEnsureService.call(
        project: project,
        logger: @logger,
        wait: true,
        user_id: @user.id,
        timeout_sec: @parse_timeout_sec
      )
      if umap_result.error
        raise Error, "Spatial UMAP failed for project=#{project.key}: #{umap_result.error}"
      elsif umap_result.skipped
        @logger.info(
          "[ExternalCatalog] Spatial UMAP skipped (#{umap_result.reason}) " \
          "source=#{entry.source}/#{entry.external_id} project=#{project.key}"
        )
      else
        @logger.info(
          "[ExternalCatalog] Spatial UMAP ready pca_run=#{umap_result.pca_run&.id} " \
          "umap_run=#{umap_result.umap_run&.id} project=#{project.key}"
        )
      end
      if project.project_type&.sc_like?
        Basic.refresh_analysis_pipeline_for_project(@logger, project)
        validate_loom_or_raise!(project)
        mark_pipeline!(scfair_loom_valid: true)
        export_h5ad_chunked_or_raise!(project)
        mark_pipeline!(h5ad_export: true)
        validate_h5ad_or_raise!(project)
        mark_pipeline!(scfair_h5ad_valid: true)
      else
        Basic.ensure_h5ad_exports_for_project(@logger, project, project.user_id, default_policy: true)
        mark_pipeline!(h5ad_export: h5ad_export_ready?(project))
      end
      finalize_project_visibility!(project)
      archive_project!(project) unless @skip_archive

      @logger.info(
        "[ExternalCatalog] done source=#{entry.source} id=#{entry.external_id} " \
        "project_id=#{project.id} key=#{project.key} public=#{project.public?}"
      )
      @last_import_outcome = :created
      project
    end

    public

    attr_reader :last_import_outcome, :last_pipeline_status

    private

    def reset_pipeline_status!
      @last_pipeline_status = ExternalCatalog::ImportSuccessRegistry.empty_status
    end

    def report_progress!(step:, **extra)
      return if @progress_candidate_id.blank?

      raise_if_cancelled!
      ExternalCatalog::ImportProgress.report(@progress_candidate_id, step: step, **extra)
    end

    # Guest started another sandbox project meanwhile: stop before touching its sandbox.
    def raise_if_cancelled!
      ExternalCatalog::ImportProgress.raise_if_cancelled!(@progress_candidate_id) if @progress_candidate_id.present?
    end

    def mark_pipeline!(**attrs)
      @last_pipeline_status = @last_pipeline_status.merge(attrs)
    end

    def find_live_project_by_content_and_preparsing(sha, fingerprint)
      return nil if sha.blank? || fingerprint.blank?

      Project.where(input_content_sha256: sha.to_s, input_preparsing_fingerprint: fingerprint.to_s)
             .where(being_deleted: [false, nil])
             .order(Arel.sql('CASE WHEN public THEN 0 ELSE 1 END'), id: :asc)
             .first
    end

    def preparsing_fingerprint(attrs)
      self.class.preparsing_fingerprint(attrs)
    end

    def build_parsing_attrs(entry, sel_name, dims, file_type)
      parsing_attrs = { file_type: file_type.presence || 'H5AD' }
      if sel_name.present? && parsing_attrs[:file_type].to_s.upcase != 'RAW_TEXT'
        parsing_attrs[:sel_name] = sel_name
      end
      parsing_attrs[:nber_rows] = dims[:nber_rows] if dims[:nber_rows].present?
      parsing_attrs[:nber_cols] = dims[:nber_cols] if dims[:nber_cols].present?

      if entry.source.to_s == 'geo' && %w[series_matrix counts_table].include?(entry.format_kind.to_s)
        parsing_attrs[:file_type] = 'RAW_TEXT'
        parsing_attrs[:has_header] = '1'
        parsing_attrs[:gene_name_col] = 'first'
        parsing_attrs[:delimiter] = ''
        parsing_attrs.delete(:sel_name)
      end
      parsing_attrs
    end

    # Attach this catalog entry's provider onto an existing ASAP project that already
    # has the same input file content and preparsing params. Also merge identifiers /
    # publications from this source. Candidate↔project join + optional import_project_id
    # are set by the importer caller.
    def link_existing_project!(project, entry, provider)
      attach_provider_label!(project, provider, entry)
      attach_reference_metadata!(project, entry)
      if project.project_collection_id.blank?
        attach_project_collection!(project, entry)
      end
      @logger.info(
        "[ExternalCatalog] linked source=#{entry.source}/#{entry.external_id} " \
        "provider=#{provider.tag} onto project=#{project.key}"
      )
      project
    end

    # A failed import deletes the download it made unless a project already uses it: a retry downloads
    # again anyway. A paused import (NeedsUserChoice) keeps it for the project form.
    def discard_failed_download!
      fu = @downloaded_fu && Fu.find_by(id: @downloaded_fu.id)
      @downloaded_fu = nil
      return if fu.nil? || fu.project_id.present? || Project.exists?(fu_id: fu.id)

      @logger.info("[ExternalCatalog] import failed: deleting unused download Fu##{fu.id}")
      discard_unused_fu!(fu)
    end

    def discard_unused_fu!(fu)
      return unless fu

      upload_dir = begin
        fu.upload_dir
      rescue StandardError
        nil
      end
      fu.destroy!
      if upload_dir && upload_dir.exist?
        FileUtils.rm_rf(upload_dir)
      end
    rescue StandardError => e
      @logger.warn("[ExternalCatalog] could not discard unused Fu##{fu&.id}: #{e.class} #{e.message}")
    end

    def ensure_provider!(entry)
      provider = Provider.find_or_create_by!(tag: entry.provider_tag) do |p|
        p.name = entry.provider_name
        p.description = provider_description_for(entry)
      end

      desired_mask =
        case entry.source.to_s
        when 'hca'
          'https://data.humancellatlas.org/explore/projects/#{id}'
        when 'geo'
          'https://www.ncbi.nlm.nih.gov/geo/query/acc.cgi?acc=#{id}'
        when 'cellxgene'
          # ProviderProject key is the CELLxGENE dataset_id.
          'https://cellxgene.cziscience.com/e/#{id}.cxg/'
        when 'bgee'
          # Bgee curated experiment page (ids are typically SRA/ENA study accessions).
          'https://www.bgee.org/experiment/#{id}'
        when 'ebi_sc'
          'https://www.ebi.ac.uk/gxa/sc/experiments/#{id}'
        when 'broad_scp'
          'https://singlecell.broadinstitute.org/single_cell/study/#{id}'
        when 'hubmap'
          'https://portal.hubmapconsortium.org/browse/dataset/#{id}'
        when 'matkp'
          'https://matkp.org/datasets.html?dataset=#{id}'
        end

      if desired_mask.present? && provider.url_mask != desired_mask
        provider.update!(url_mask: desired_mask)
      end
      if provider.name != entry.provider_name
        provider.update!(name: entry.provider_name)
      end
      desired_description = provider_description_for(entry)
      if desired_description.present? && provider.description != desired_description
        provider.update!(description: desired_description)
      end
      provider
    end

    def provider_description_for(entry)
      if entry.source.to_s == 'broad_scp'
        ExternalCatalog::BroadScpCatalog::PROVIDER_DESCRIPTION
      else
        "Imported from #{entry.provider_name} catalog"
      end
    end

    def project_import_description(entry)
      if entry.source.to_s == 'broad_scp'
        ExternalCatalog::BroadScpCatalog.project_description_for(entry)
      else
        "Imported from #{entry.provider_name} (#{entry.external_id})"
      end
    end

    def already_imported?(provider, external_id)
      pp = ProviderProject.find_by(provider_id: provider.id, key: external_id.to_s)
      return false unless pp

      pp.projects.where(being_deleted: [false, nil]).exists?
    end

    # Catalog import always creates sc projects (GEO bulk stays bulk).
    # Assay-based spat/atac/multi assignment is left to user-created projects.
    def project_type_for(entry)
      tag = entry.project_type_tag.to_s == 'bulk' ? 'bulk' : 'sc'
      ptype = ProjectType.ensure_for_tag!(tag)
      raise Error, "No ProjectType for tag=#{tag.inspect}" unless ptype

      ptype
    end

    def resolve_organism!(entry)
      tax_id = entry.tax_id.to_i
      label = entry.organism_label.to_s.split(';').map(&:strip).reject(&:blank?).first

      if tax_id <= 0 && label.present?
        tax_id = HcaCatalog::SPECIES_TAX[label.downcase].to_i
      end

      if tax_id <= 0 && label.present?
        local = Organism.where('LOWER(name) = ?', label.downcase).where(obsolete: [false, nil]).order(:id).first
        if local
          @logger.info("[ExternalCatalog] organism by name #{label.inspect} -> id=#{local.id} tax_id=#{local.tax_id}")
          return local
        end
      end

      if tax_id <= 0
        organism_not_resolved!(
          "Missing tax_id for #{entry.source}/#{entry.external_id} (#{label})",
          tax_id: nil, label: label
        )
      end

      matches = version_organisms.select { |o| o['tax_id'].to_i == tax_id }
      if matches.empty?
        organism_not_resolved!("No ASAP organism for tax_id=#{tax_id} (#{label})", tax_id: tax_id, label: label)
      end

      chosen =
        matches.find { |o| o['short_name'].to_s.split.size == 1 } ||
        matches.min_by { |o| o['id'].to_i }

      organism = Organism.find_by(id: chosen['id'])
      raise SkipEntry, "Organism id=#{chosen['id']} not in local organisms table" unless organism

      @logger.info(
        "[ExternalCatalog] organism tax_id=#{tax_id} -> id=#{organism.id} " \
        "name=#{organism.name} short_name=#{chosen['short_name']}"
      )
      organism
    end

    def organism_not_resolved!(message, tax_id:, label:)
      if @ask_user_choice
        raise NeedsUserChoice.new(message, reason: :organism, tax_id: tax_id, organism_label: label)
      end

      raise SkipEntry, message
    end

    # An archive (tar / tgz), H5AD or RDS may hold several datasets. Unless its provider records one dataset per
    # file (SINGLE_DATASET_SOURCES) or the catalog listed exactly one (entry.n_datasets), the user checks its
    # content in the project form; a batch import skips it rather than guess.
    def dataset_count_unknown?(entry)
      return false if SINGLE_DATASET_SOURCES.include?(entry.source.to_s)
      return false if entry.n_datasets.to_i == 1

      kind = entry.format_kind.to_s
      name = entry.filename.to_s.downcase
      %w[h5ad rds archive_table].include?(kind) || name.end_with?('.tar', '.tar.gz', '.tgz')
    end

    def h5ad_entry?(entry)
      entry.format_kind.to_s == 'h5ad' && normalized_mtx_companions(entry).nil? &&
        !entry.filename.to_s.downcase.end_with?('.gz')
    end

    # Text matrices the importer rewrites itself (GEO tables, MATKP) have fixed parsing parameters.
    def converted_text_entry?(entry)
      (entry.source.to_s == 'geo' && %w[series_matrix counts_table].include?(entry.format_kind.to_s)) ||
        (entry.source.to_s == 'matkp' && entry.format_kind.to_s == 'zip')
    end

    # Downloaded file preparsed as a text matrix whose delimiter / gene column / header the user may set.
    def user_text_matrix?(fu, entry)
      return false if converted_text_entry?(entry) || normalized_mtx_companions(entry)

      preparsing_output(fu)['detected_format'].to_s.upcase == 'RAW_TEXT'
    end

    def preparsing_output(fu)
      path = fu&.upload_dir&.join('output.json')
      path && File.exist?(path) ? Basic.safe_parse_json(File.read(path), {}) : {}
    end

    # [organism_id, "where it was found"]: an H5AD's /uns first, then the gene ids of the preparsed matrix.
    def suggest_organism_for(fu, entry)
      suggested = h5ad_entry?(entry) ? suggest_organism_from_h5ad(fu) : [nil, nil]
      suggested = suggest_organism_from_gene_ids(fu) if suggested.first.nil?
      suggested
    end

    def suggest_organism_from_gene_ids(fu)
      genes = Array(preparsing_output(fu)['list_groups']).flat_map { |g| Array(g['genes']) }.map(&:to_s)
      tax_ids = genes.filter_map do |gene|
        GENE_ID_PREFIX_TAX.find { |re, _tax| gene.match?(re) }&.last
      end
      return [nil, nil] if tax_ids.empty?

      tax_id, count = tax_ids.tally.max_by { |_tax, n| n }
      return [nil, nil] if count * 2 <= genes.size

      organism = version_organism_for_tax_id(tax_id)
      return [nil, nil] unless organism

      example = genes.find { |g| GENE_ID_PREFIX_TAX.any? { |re, t| t == tax_id && g.match?(re) } }
      [organism.id, "gene ids such as #{example}"]
    rescue StandardError => e
      @logger.warn("[ExternalCatalog] could not read the gene ids of Fu##{fu&.id}: #{e.class} #{e.message}")
      [nil, nil]
    end

    # [organism_id, "where it was found"] from the H5AD's /uns (CELLxGENE schema), or [nil, nil] when the
    # file says nothing usable or names a species that is not in this ASAP version either.
    def suggest_organism_from_h5ad(fu)
      uns = read_h5ad_uns_organism(fu)
      term = uns['organism_ontology_term_id'].to_s
      name = uns['organism'].to_s

      tax_id = term[/\ANCBITaxon:(\d+)\z/i, 1].to_i
      if tax_id.positive? && (organism = version_organism_for_tax_id(tax_id))
        return [organism.id, "#{H5AD_UNS_ORGANISM_TERM} = #{term}"]
      end

      if name.present?
        row = version_organisms.find { |o| o['name'].to_s.casecmp?(name) }
        organism = Organism.find_by(id: row['id']) if row
        organism ||= version_organism_for_tax_id(HcaCatalog::SPECIES_TAX[name.downcase].to_i)
        return [organism.id, "#{H5AD_UNS_ORGANISM} = #{name}"] if organism
      end

      @logger.info("[ExternalCatalog] no ASAP organism in /uns of Fu##{fu.id}: term=#{term.inspect} name=#{name.inspect}")
      [nil, nil]
    rescue StandardError => e
      @logger.warn("[ExternalCatalog] could not read the organism in /uns of Fu##{fu&.id}: #{e.class} #{e.message}")
      [nil, nil]
    end

    def read_h5ad_uns_organism(fu)
      path = fu.upload_dir.join(fu.upload_file_name)
      return {} unless File.exist?(path)

      stdout, stderr, status = H5DataService.docker_exec_h5_python3!(
        path.to_s,
        stdin_data: H5AD_UNS_ORGANISM_PY,
        timeout_seconds: H5AD_UNS_READ_TIMEOUT_SECONDS
      )
      raise Error, "h5py failed: #{stderr.presence || stdout}".truncate(500) unless status.success?

      parsed = JSON.parse(stdout.to_s.lines.last.to_s)
      parsed.is_a?(Hash) ? parsed : {}
    end

    def version_organism_for_tax_id(tax_id)
      return nil unless tax_id.to_i.positive?

      matches = version_organisms.select { |o| o['tax_id'].to_i == tax_id.to_i }
      chosen = matches.find { |o| o['short_name'].to_s.split.size == 1 } || matches.min_by { |o| o['id'].to_i }
      chosen && Organism.find_by(id: chosen['id'])
    end

    def version_organisms
      @version_organisms ||= begin
        env_data = Basic.safe_parse_json(@version.env_json, {})
        db_name = env_data['asap_data_db_name'].to_s.strip
        raise Error, "Version #{@version.id} missing asap_data_db_name" if db_name.blank?

        RemoteOrganism.list_for_version(db_name)
      end
    end

    def download_and_preparse!(entry, organism)
      if entry.source.to_s == 'broad_scp'
        begin
          ExternalCatalog::BroadScpCatalog.assert_redistributable!(
            entry.external_id,
            download_url: entry.url,
            logger: @logger
          )
        rescue ExternalCatalog::BroadScpCatalog::NotRedistributable => e
          raise SkipEntry, e.message
        rescue ExternalCatalog::BroadScpCatalog::MissingAccessToken => e
          raise Error, e.message
        end
      end

      companions = normalized_mtx_companions(entry)
      if companions
        return download_mtx_triplet_and_preparse!(entry, organism, companions)
      end

      original_name = entry.filename.presence ||
                      URI.parse(entry.url).path.to_s.split('/').last.presence ||
                      'input_file'
      original_name = original_name.gsub(/[()\[\]#?$]/, '')
      ext = ProjectInputFinalizerService.extract_upload_extension(original_name)
      ext = '.bin' if ext.blank?
      input_filename = "input_file#{ext}"

      fu = Fu.create!(
        user_id: @user.id,
        upload_file_name: input_filename,
        upload_file_size: 0,
        status: 'downloading',
        name: original_name,
        url: entry.url
      )
      @downloaded_fu = fu

      FuDownloadFromUrlJob.perform_now(
        fu.id,
        entry.url,
        organism_id: organism&.id,
        version_id: @version.id,
        import_progress_candidate_id: @progress_candidate_id,
        size_hint: entry.filesize
      )
      fu.reload

      unless %w[preparsed completed uploaded].include?(fu.status.to_s)
        raise Error, "Download/preparse failed for Fu##{fu.id} status=#{fu.status}"
      end

      if entry.format_kind.to_s == 'series_matrix'
        convert_series_matrix_fu!(fu, entry, organism)
        fu.reload
        unless %w[preparsed completed uploaded].include?(fu.status.to_s)
          raise Error, "series_matrix re-preparse failed for Fu##{fu.id} status=#{fu.status}"
        end
      elsif entry.source.to_s == 'geo' && entry.format_kind.to_s == 'counts_table'
        normalize_counts_table_fu!(fu, entry, organism)
        fu.reload
      elsif entry.source.to_s == 'matkp' && entry.format_kind.to_s == 'zip'
        extract_matkp_norm_counts_fu!(fu, entry, organism)
        fu.reload
        unless %w[preparsed completed uploaded].include?(fu.status.to_s)
          raise Error, "MATKP norm_counts re-preparse failed for Fu##{fu.id} status=#{fu.status}"
        end
      end

      fu
    end

    # MTX imports need barcodes + features beside matrix.mtx under fus/<id>/input_file/.
    # Preparsing receives the mtx path; parsing later uses the whole directory.
    def download_mtx_triplet_and_preparse!(entry, organism, companions)
      matrix_name = entry.filename.presence ||
                    URI.parse(entry.url).path.to_s.split('/').last.presence ||
                    'matrix.mtx'
      matrix_name = matrix_name.gsub(/[()\[\]#?$]/, '')

      fu = Fu.create!(
        user_id: @user.id,
        upload_file_name: 'input_file/matrix.mtx',
        upload_file_size: 0,
        status: 'downloading',
        name: matrix_name,
        url: entry.url
      )
      @downloaded_fu = fu

      bundle_dir = fu.upload_dir.join('input_file')
      FileUtils.mkdir_p(bundle_dir)
      ExternalCatalog::ImportProgress.report(@progress_candidate_id, step: 'downloading') if @progress_candidate_id

      download_mtx_member_to_canonical!(
        fu: fu,
        url: entry.url,
        dest_path: bundle_dir.join('matrix.mtx'),
        source_filename: matrix_name
      )
      companions.each do |companion|
        canonical =
          case companion[:role].to_s
          when 'barcodes' then 'barcodes.tsv'
          when 'features' then 'features.tsv'
          else
            raise Error, "Unknown MTX companion role=#{companion[:role].inspect}"
          end
        download_mtx_member_to_canonical!(
          fu: fu,
          url: companion[:url],
          dest_path: bundle_dir.join(canonical),
          source_filename: companion[:filename]
        )
      end

      %w[matrix.mtx barcodes.tsv features.tsv].each do |name|
        path = bundle_dir.join(name)
        raise Error, "Missing #{name} after MTX triplet download for Fu##{fu.id}" unless path.file? && path.size.positive?
      end

      matrix_path = bundle_dir.join('matrix.mtx')
      content_sha256 = InputFileSha256.hexdigest_file(matrix_path)
      fu.update!(
        upload_file_name: 'input_file/matrix.mtx',
        upload_file_size: File.size(matrix_path),
        content_sha256: content_sha256,
        status: 'preparsing',
        preparsing_version_id: @version.id
      )
      InputFileSha256.clear_state!(fu.id)
      ExternalCatalog::ImportProgress.report(@progress_candidate_id, step: 'preparsing') if @progress_candidate_id

      FuPreparsingService.new(
        fu,
        organism_id: organism&.id,
        version_id: @version.id
      ).call
      fu.update!(status: 'preparsed')
      fu
    end

    def normalized_mtx_companions(entry)
      raw = Array(entry.companion_files)
      return nil if raw.empty?

      by_role = {}
      raw.each do |item|
        next unless item.is_a?(Hash)

        role = (item[:role] || item['role']).to_s
        url = (item[:url] || item['url']).to_s
        filename = (item[:filename] || item['filename']).to_s
        next unless %w[barcodes features].include?(role) && url.present?

        by_role[role] = { role: role, url: url, filename: filename.presence || File.basename(URI.parse(url).path.to_s) }
      end
      return nil unless by_role['barcodes'] && by_role['features']

      [by_role['barcodes'], by_role['features']]
    rescue URI::InvalidURIError
      nil
    end

    def download_mtx_member_to_canonical!(fu:, url:, dest_path:, source_filename:)
      staging = dest_path.dirname.join("#{dest_path.basename}.download")
      FileUtils.rm_f(staging)
      UrlDownloadService.new(fu: fu, url: url, dest_path: staging.to_s).call
      raise Error, "Downloaded empty MTX member from #{url}" unless staging.file? && staging.size.positive?

      compressed =
        source_filename.to_s.downcase.end_with?('.gz') ||
        begin
          File.open(staging, 'rb') { |f| f.read(2) } == "\x1f\x8b".b
        end

      FileUtils.rm_f(dest_path)
      if compressed
        Zlib::GzipReader.open(staging.to_s) do |gz|
          File.open(dest_path, 'wb') { |out| IO.copy_stream(gz, out) }
        end
      else
        FileUtils.mv(staging, dest_path)
      end
      FileUtils.rm_f(staging)
      raise Error, "Empty MTX member after materialize at #{dest_path}" unless dest_path.file? && dest_path.size.positive?
    end

    # MATKP download_public ZIPs contain norm_counts.tsv.gz (+ metadata). ASAP needs the TSV.
    def extract_matkp_norm_counts_fu!(fu, entry, organism)
      upload_dir = fu.upload_dir
      matrix_name = 'norm_counts.tsv.gz'
      extracted = upload_dir.join(matrix_name)

      unless File.exist?(extracted)
        found = Dir.glob(upload_dir.join('**', matrix_name)).find { |p| File.file?(p) }
        if found
          FileUtils.mv(found, extracted) unless File.expand_path(found) == extracted.to_s
        else
          zip_path = [
            upload_dir.join(fu.upload_file_name),
            *Dir.glob(upload_dir.join('*.zip'))
          ].find { |p| p && File.file?(p) && p.to_s.downcase.end_with?('.zip') }
          raise Error, "Missing MATKP zip for Fu##{fu.id}" unless zip_path

          require 'zip'
          # rubyzip 3 + Ruby 3.4: extract(path) joins under CWD; use destination_directory.
          Zip::File.open(zip_path.to_s) do |zip_file|
            entry_zip = zip_file.find_entry(matrix_name) ||
                        zip_file.entries.find { |e| File.basename(e.name) == matrix_name }
            unless entry_zip
              raise SkipEntry, "MATKP zip missing #{matrix_name} for #{entry.external_id}"
            end

            entry_zip.extract(matrix_name, destination_directory: upload_dir.to_s) { true }
          end
          File.delete(zip_path) if File.exist?(zip_path)
        end
      end

      raise Error, "Missing #{matrix_name} after MATKP extract for Fu##{fu.id}" unless File.exist?(extracted)

      fu.update!(
        upload_file_name: matrix_name,
        upload_file_size: File.size(extracted),
        name: matrix_name,
        status: 'preparsing'
      )
      FuPreparsingService.new(
        fu,
        organism_id: organism&.id,
        version_id: @version.id,
        delimiter: "\t"
      ).call
      fu.update!(status: 'preparsed')
    end

    def text_delimiter_for(entry)
      name = entry.filename.to_s.downcase
      return ',' if name.end_with?('.csv', '.csv.gz')
      return "\t" if name.end_with?('.tsv', '.tsv.gz') ||
                    name.end_with?('.txt', '.txt.gz') ||
                    entry.format_kind.to_s == 'series_matrix'

      ''
    end

    def re_preparse_text_fu!(fu, organism, delimiter:)
      return if delimiter.blank?

      @logger.info("[ExternalCatalog] re-preparsing Fu##{fu.id} as RAW_TEXT delimiter=#{delimiter.inspect}")
      fu.update!(status: 'preparsing')
      FuPreparsingService.new(
        fu,
        organism_id: organism.id,
        version_id: @version.id,
        delimiter: delimiter
      ).call
      fu.update!(status: 'preparsed')
    end

    COUNTS_ANNOTATION_HEADERS = %w[
      geneid gene_id gene genes id_ref id chr chromosome chrom start end strand length
      gene_name gene_symbol symbol description biotype feature name
    ].freeze

    # Deposit often includes featureCounts annotation columns; keep gene id + numeric samples only.
    def normalize_counts_table_fu!(fu, entry, organism)
      src = fu.upload_dir.join(fu.upload_file_name)
      raise Error, "Missing counts table for Fu##{fu.id}" unless File.exist?(src)

      delimiter = text_delimiter_for(entry)
      delimiter = ',' if delimiter.blank? && entry.filename.to_s.downcase.include?('.csv')
      delimiter = "\t" if delimiter.blank?

      raw =
        if src.to_s.end_with?('.gz')
          Zlib::GzipReader.open(src) { |gz| gz.read }
        else
          File.read(src)
        end
      raw = raw.to_s.sub(/\A\uFEFF/, '')

      require 'csv'
      table = CSV.parse(raw, headers: true, col_sep: delimiter, liberal_parsing: true)
      raise SkipEntry, "counts table empty for #{entry.external_id}" if table.headers.blank? || table.size < 2

      headers = table.headers.map { |h| h.to_s.strip }
      gene_header = headers.first
      raise SkipEntry, "counts table missing gene column for #{entry.external_id}" if gene_header.blank?

      sample_headers = headers.drop(1).reject do |h|
        COUNTS_ANNOTATION_HEADERS.include?(h.to_s.downcase.strip)
      end
      if sample_headers.empty?
        raise SkipEntry, "counts table has no sample columns for #{entry.external_id}"
      end

      # Keep only columns that look numeric on a sample of rows.
      probe = table.first([50, table.size].min)
      numeric_headers = sample_headers.select do |h|
        vals = probe.map { |row| row[h].to_s.strip }.reject(&:blank?)
        next false if vals.empty?

        ok = vals.count { |v| v.match?(/\A[+-]?\d+(\.\d+)?([eE][+-]?\d+)?\z/) }
        ok.fdiv(vals.size) >= 0.9
      end
      if numeric_headers.size < 2
        raise SkipEntry,
              "counts table has too few numeric sample columns (#{numeric_headers.size}) for #{entry.external_id}"
      end

      out_name = 'input_file.txt'
      out_path = fu.upload_dir.join(out_name)
      CSV.open(out_path, 'w', col_sep: "\t") do |csv|
        csv << ([gene_header] + numeric_headers)
        table.each do |row|
          gene = row[gene_header].to_s.strip
          next if gene.blank?

          values = numeric_headers.map do |h|
            v = row[h].to_s.strip
            v.presence || '0'
          end
          csv << ([gene] + values)
        end
      end

      File.delete(src) if src.to_s != out_path.to_s && File.exist?(src)
      fu.update!(
        upload_file_name: out_name,
        upload_file_size: File.size(out_path),
        name: "#{File.basename(entry.filename.to_s.sub(/\.gz\z/i, ''))}.tsv",
        status: 'preparsing'
      )
      FuPreparsingService.new(
        fu,
        organism_id: organism&.id,
        version_id: @version.id,
        delimiter: ''
      ).call
      fu.update!(status: 'preparsed')
    end

    # GEO series_matrix is SOFT metadata wrapping a tab table; ASAP needs the table alone.
    def convert_series_matrix_fu!(fu, entry, organism)
      src = fu.upload_dir.join(fu.upload_file_name)
      raise Error, "Missing series_matrix file for Fu##{fu.id}" unless File.exist?(src)

      raw =
        if src.to_s.end_with?('.gz')
          Zlib::GzipReader.open(src) { |gz| gz.read }
        else
          File.read(src)
        end

      lines = raw.to_s.lines.map(&:chomp)
      begin_idx = lines.index { |l| l.strip == '!series_matrix_table_begin' }
      end_idx = lines.index { |l| l.strip == '!series_matrix_table_end' }
      unless begin_idx && end_idx && end_idx > begin_idx + 1
        raise SkipEntry, "series_matrix has no expression table for #{entry.external_id}"
      end

      table_lines = lines[(begin_idx + 1)...end_idx].reject(&:blank?)
      if table_lines.size < 2
        raise SkipEntry, "series_matrix expression table empty for #{entry.external_id}"
      end

      cleaned = table_lines.map do |line|
        line.split("\t").map { |cell| cell.to_s.gsub(/\A"|"\z/, '') }.join("\t")
      end

      out_name = 'input_file.txt'
      out_path = fu.upload_dir.join(out_name)
      File.write(out_path, "#{cleaned.join("\n")}\n")
      File.delete(src) if src.to_s != out_path.to_s && File.exist?(src)

      fu.update!(
        upload_file_name: out_name,
        upload_file_size: File.size(out_path),
        name: "#{File.basename(entry.filename.to_s, '.gz')}.tsv",
        status: 'preparsing'
      )
      FuPreparsingService.new(
        fu,
        organism_id: organism&.id,
        version_id: @version.id,
        delimiter: ''
      ).call
      fu.update!(status: 'preparsed')
    end

    def choose_matrix_selection!(fu, organism)
      output_path = fu.upload_dir.join('output.json')
      raise Error, "Missing preparsing output.json for Fu##{fu.id}" unless File.exist?(output_path)

      output = Basic.safe_parse_json(File.read(output_path), {})
      file_type = Basic.effective_preparsing_file_type(output).presence || output['detected_format'].to_s
      groups = Array(output['list_groups'])
      paths = groups.map { |g| g['group'].to_s }.reject(&:blank?)

      if paths.empty?
        # An archive the preparser did not open itself (e.g. a GEO RAW.tar with one MTX triplet per sample)
        # lists its members in list_files and no group: a member must be chosen, never a project made of it.
        members = archive_members_awaiting_choice(output, file_type)
        if members.any?
          if @ask_user_choice
            raise NeedsUserChoice.new(
              "Archive members (#{members.join(', ')}): waiting for a choice", reason: :archive, fu: fu,
              organism_id: organism&.id
            )
          end

          raise Error, "Archive members need a choice: #{members.join(', ')}"
        end

        # Some formats still parse with empty list_groups in edge cases; persist type only.
        return [nil, {}, file_type]
      end

      sel_name = nil
      if file_type.to_s.upcase == 'H5AD'
        choices = H5adMatrixChoice.choices(groups)
        sel_name =
          if paths.include?(RAW_SEL)
            RAW_SEL
          elsif paths.size == 1
            normalize_sel_path(paths.first)
          elsif @ask_user_choice
            raise NeedsUserChoice.new(
              "Several H5AD matrices (#{choices.map { |c| c['path'] }.join(', ')}): waiting for a choice",
              reason: :matrix, fu: fu, organism_id: organism&.id
            )
          else
            H5adMatrixChoice.recommended(choices).tap do |chosen|
              @logger.info(
                "[ExternalCatalog] Fu##{fu.id} has several H5AD matrices (#{paths.join(', ')}); using #{chosen}"
              )
            end
          end

        if sel_name == RAW_SEL
          @logger.info("[ExternalCatalog] re-preparsing Fu##{fu.id} with sel=#{RAW_SEL}")
          fu.update!(status: 'preparsing')
          FuPreparsingService.new(
            fu,
            organism_id: organism.id,
            version_id: @version.id,
            sel: RAW_SEL
          ).call
          fu.update!(status: 'preparsed')
          output = Basic.safe_parse_json(File.read(output_path), {})
          groups = Array(output['list_groups'])
          file_type = Basic.effective_preparsing_file_type(output).presence || file_type
        end
      elsif file_type.to_s.upcase == 'RAW_TEXT'
        sel_name = nil
      elsif paths.size == 1
        # LOOM / RDS / single archive member — keep group name when useful for archives.
        sel_name = paths.first
        sel_name = nil if file_type.to_s.upcase == 'LOOM'
      elsif %w[ARCHIVE ARCHIVE_COMPRESSED COMPRESSED].include?(file_type.to_s.upcase)
        if @ask_user_choice
          raise NeedsUserChoice.new(
            "Several archive members (#{paths.join(', ')}): waiting for a choice", reason: :archive, fu: fu,
            organism_id: organism&.id
          )
        end

        raise Error, "Ambiguous archive members: #{paths.join(', ')}"
      elsif @ask_user_choice
        raise NeedsUserChoice.new(
          "Several datasets (#{paths.join(', ')}): waiting for a choice", reason: :dataset, fu: fu,
          organism_id: organism&.id
        )
      else
        sel_name = paths.first
      end

      selected =
        if sel_name
          groups.find { |g| g['group'].to_s == sel_name } ||
            groups.find { |g| H5adMatrixChoice.normalize_path(g['group']) == sel_name } ||
            groups.first
        else
          groups.first
        end
      dims = {
        nber_rows: selected && (selected['nber_rows'] || selected['nb_genes']),
        nber_cols: selected && (selected['nber_cols'] || selected['nb_cells'])
      }
      [sel_name, dims, file_type]
    end

    # Members of an ARCHIVE* preparsing output (list_files), [] for any other format.
    def archive_members_awaiting_choice(output, file_type)
      return [] unless file_type.to_s.upcase.start_with?('ARCHIVE')

      Basic.mtx_archive_list_paths(output['list_files'])
    end

    def normalize_sel_path(path)
      p = path.to_s
      return p if p.start_with?('/')
      return '/X' if p == 'X'

      "/layers/#{p}"
    end

    def create_project!(entry, fu, organism, parsing_attrs, preparsing_fp)
      ptype = project_type_for(entry)
      if @sandbox
        # Last check: replacing now would destroy the sandbox project the guest just created.
        raise_if_cancelled!
        replace_existing_sandbox_project!
      end

      project = Project.new(
        user_id: @user.id,
        key: @sandbox ? @sandbox_key : Project.generate_unique_key,
        name: entry.project_name,
        description: project_import_description(entry),
        organism_id: organism.id,
        project_type_id: ptype.id,
        version_id: @version.id,
        fu_id: fu.id,
        nber_rows: parsing_attrs[:nber_rows],
        nber_cols: parsing_attrs[:nber_cols],
        parsing_attrs_json: parsing_attrs.to_json,
        input_preparsing_fingerprint: preparsing_fp,
        status_id: Status.find_by(name: 'pending')&.id || 1,
        sandbox: @sandbox
      )
      project.save!
      project.ensure_project_steps

      user_data_dir = ENV['USER_DATA_DIR'] || Rails.root.join('storage', 'user_data').to_s
      project_dir = Pathname.new(user_data_dir) + project.user_id.to_s + project.key
      FileUtils.mkdir_p(project_dir)

      ProjectInputFinalizerService.call(
        project: project,
        project_dir: project_dir,
        input_file: fu,
        formats_by_name: @formats_by_name,
        logger: @logger
      )

      project.parse_files({})
      project
    end

    # Guest sandboxes reuse session[:sandbox] as the project key (same as projects#create).
    def replace_existing_sandbox_project!
      existing = Project.find_by(key: @sandbox_key)
      return unless existing

      Fu.where(project_id: existing.id).update_all(project_id: nil)
      existing.destroy!
      @logger.info("[ExternalCatalog] replaced existing sandbox project key=#{@sandbox_key}")
    end

    def attach_project_collection!(project, entry)
      collection_id = entry.collection_id.to_s.strip.presence
      return if collection_id.blank?
      return if project.project_collection_id.present?

      collection_url =
        case entry.source.to_s
        when 'cellxgene'
          "https://cellxgene.cziscience.com/collections/#{collection_id}"
        when 'hca'
          "https://data.humancellatlas.org/explore/projects/#{collection_id}"
        when 'broad_scp'
          ExternalCatalog::BroadScpCatalog.collection_page_url(collection_id)
        else
          entry.source_page_url.to_s.presence
        end

      collection = ProjectCollection.upsert_from_catalog!(
        source: entry.source.to_s,
        external_key: collection_id,
        title: entry.collection_title,
        description: entry.collection_description,
        source_page_url: collection_url
      )
      project.update!(project_collection_id: collection.id)
    end

    def attach_provider_label!(project, provider, entry)
      pp = ProviderProject.find_or_initialize_by(provider_id: provider.id, key: entry.external_id.to_s)
      pp.title = entry.project_name(max_length: 255)
      pp.filename = entry.filename.presence || File.basename(URI.parse(entry.url).path.to_s).presence
      attrs = Basic.safe_parse_json(pp.attrs_json, {})
      attrs['source_url'] = entry.url
      attrs['organism_label'] = entry.organism_label
      attrs['tax_id'] = entry.tax_id
      attrs['format_kind'] = entry.format_kind
      attrs['project_type_tag'] = entry.project_type_tag
      attrs['dois'] = entry.normalized_dois
      attrs['pmids'] = entry.normalized_pmids
      attrs['identifiers'] = entry.normalized_identifiers
      if entry.source_page_url.present?
        attrs['source_page_url'] = entry.source_page_url.to_s
      elsif provider.url_mask.present?
        attrs['source_page_url'] = provider.url_mask.gsub('#{id}', entry.external_id.to_s)
      end
      pp.attrs_json = attrs.to_json
      pp.save!

      unless project.provider_projects.exists?(id: pp.id)
        project.provider_projects << pp
      end
    end

    # Publication (DOI / PMID → Article + project.doi) and dataset accessions → ExpEntry.
    def attach_reference_metadata!(project, entry)
      attach_publications!(project, entry)
      attach_exp_identifiers!(project, entry)
    end

    def attach_publications!(project, entry)
      dois = entry.normalized_dois
      pmids = entry.normalized_pmids
      return if dois.empty? && pmids.empty?

      if pmids.any?
        Fetch.load_articles(pmids.join(';'))
        pmids.each do |pmid|
          article = Article.find_by(pmid: pmid)
          next unless article

          project.articles << article unless project.articles.exists?(id: article.id)
          dois << ReferenceIds.normalize_doi(article.doi) if article.doi.present?
        end
      end

      dois = dois.compact.uniq
      dois.each do |doi|
        article = Article.find_by(doi: doi)
        if article.nil?
          info = Fetch.doi_info(doi)
          next if info.blank? || info[:doi].blank?

          article = Article.create!(info)
        end
        project.articles << article unless project.articles.exists?(id: article.id)
      end

      return if dois.empty?

      existing = project.doi.to_s.split(/[\s,;]+/).map { |d| ReferenceIds.normalize_doi(d) }.compact
      merged = (existing + dois).uniq
      project.update!(doi: merged.join(', '))
      @logger.info("[ExternalCatalog] publications project=#{project.key} dois=#{merged.inspect} pmids=#{pmids.inspect}")
    end

    def attach_exp_identifiers!(project, entry)
      ids = entry.normalized_identifiers
      return if ids.empty?

      ids.each do |ref|
        kind = ref[:kind]
        value = ref[:value].to_s.strip
        type_id = ReferenceIds.type_id_for_kind(kind)
        next if type_id.blank? || value.blank?

        exp_entry =
          if kind == 'geo_series'
            Fetch.fetch_gse(value)
            ExpEntry.find_by(identifier: value, identifier_type_id: type_id) ||
              ExpEntry.find_or_initialize_by(identifier: value, identifier_type_id: type_id)
          elsif kind == 'array_express'
            Fetch.fetch_array_express(value)
            ExpEntry.find_by(identifier: value, identifier_type_id: type_id) ||
              ExpEntry.find_or_initialize_by(identifier: value, identifier_type_id: type_id)
          else
            ExpEntry.find_or_initialize_by(identifier: value, identifier_type_id: type_id)
          end

        if exp_entry.new_record?
          exp_entry.title ||= entry.title.to_s.truncate(255).presence
          exp_entry.save!
        elsif exp_entry.changed?
          exp_entry.save!
        end

        unless project.exp_entries.exists?(id: exp_entry.id)
          project.exp_entries << exp_entry
        end
      end

      # Copy a DOI onto linked exp_entries when they lack one (propagate_project_doi
      # expects a single DOI string, so handle comma-separated project.doi here).
      primary_doi = entry.normalized_dois.first ||
                    ReferenceIds.normalize_doi(project.doi.to_s.split(/[\s,;]+/).first)
      if primary_doi.present?
        project.exp_entries.where(doi: [nil, '']).find_each do |ee|
          ee.update!(doi: primary_doi)
        end
      end
      @logger.info(
        "[ExternalCatalog] exp_entries project=#{project.key} " \
        "ids=#{ids.map { |h| "#{h[:kind]}:#{h[:value]}" }.inspect}"
      )
    end

    def wait_for_parse!(project)
      success_id = Status.find_by(name: 'success')&.id
      failed_id = Status.find_by(name: 'failed')&.id
      stopped_id = Status.find_by(name: 'stopped')&.id
      deadline = Time.now + @parse_timeout_sec

      loop do
        raise_if_cancelled!
        project.reload
        run = latest_parsing_run(project)
        if run && [failed_id, stopped_id].include?(run.status_id)
          raise Error, "Parsing failed for project=#{project.key} run=#{run.id} status_id=#{run.status_id}"
        end

        loom = project_loom_path(project)
        loom_ready = loom && File.exist?(loom) && File.size(loom) > 0
        if run && run.status_id == success_id && loom_ready
          @logger.info("[ExternalCatalog] parse complete project=#{project.key} loom=#{loom}")
          return
        end

        if Time.now > deadline
          raise Error, "Parsing timed out after #{@parse_timeout_sec}s for project=#{project.key}"
        end

        @logger.info(
          "[ExternalCatalog] waiting for parse project=#{project.key} " \
          "run_status=#{run&.status_id} loom=#{loom.inspect}"
        )
        sleep POLL_INTERVAL_SEC
      end
    end

    def latest_parsing_run(project)
      asap_docker_image = Basic.get_asap_docker(project.version)
      return nil unless asap_docker_image

      parsing_step_ids = Step.where(
        docker_image_id: asap_docker_image.id,
        version_id: project.version_id,
        name: 'parsing'
      ).pluck(:id)
      return nil if parsing_step_ids.empty?

      Run.where(project_id: project.id, step_id: parsing_step_ids).order(id: :desc).first
    end

    def project_loom_path(project)
      user_data_dir = ENV['USER_DATA_DIR'] || Rails.root.join('storage', 'user_data').to_s
      primary = Pathname.new(user_data_dir).join(project.user_id.to_s, project.key, 'parsing', 'output.loom')
      return primary.to_s if File.exist?(primary)

      Dir.glob(File.join(user_data_dir, project.user_id.to_s, project.key, '**', '*.loom')).first
    end

    def run_scfair_validation!(project)
      validate_loom_or_raise!(project)
    end

    def validate_loom_or_raise!(project)
      loom_path = project_loom_path(project)
      raise Error, "No loom file found for scFAIR validation project=#{project.key}" if loom_path.blank? || !File.exist?(loom_path)

      @logger.info("[ExternalCatalog] scFAIR loom validation project=#{project.key} path=#{loom_path}")
      result = CompliancePipeline.validate_project_loom(loom_path, project, logger: @logger)
      ScfairValidationJob.persist_validation_result(project, result, loom_path)
      raise_if_scfair_issues!(result, kind: 'loom', project: project)

      @logger.info("[ExternalCatalog] scFAIR loom clean project=#{project.key}")
      result
    end

    def export_h5ad_chunked_or_raise!(project)
      loom_rel = LOOM_REL
      loom_abs = project_loom_path(project)
      raise Error, "No loom file for h5ad export project=#{project.key}" if loom_abs.blank? || !File.exist?(loom_abs)

      # Prefer canonical parsing/output.loom when present; otherwise use discovered path.
      project_dir = Basic.project_user_dir(project)
      canonical = project_dir + loom_rel
      if File.exist?(canonical)
        loom_abs = canonical.to_s
      else
        loom_rel = Pathname.new(loom_abs).relative_path_from(project_dir).to_s
      end
      h5ad_rel = Basic.h5ad_rel_path_for_loom(loom_rel)
      h5ad_abs = project_dir + h5ad_rel
      FileUtils.mkdir_p(h5ad_abs.dirname)
      File.delete(h5ad_abs) if h5ad_abs.exist?

      run_dir = project_dir.join('export_h5ad', "chunked_#{Time.now.utc.strftime('%Y%m%d%H%M%S')}")
      FileUtils.mkdir_p(run_dir)

      chunk_cells = Integer(ENV.fetch('CHUNK_CELLS', DEFAULT_H5AD_CHUNK_CELLS.to_s))
      container = ENV.fetch('ASAP_RUN_CONTAINER')
      cmd = [
        'docker', 'exec', container,
        'python', CHUNKED_H5AD_SCRIPT,
        '-i', loom_abs.to_s,
        '-o', h5ad_abs.to_s,
        '-d', run_dir.to_s,
        '--chunk-cells', chunk_cells.to_s
      ]

      @logger.info(
        "[ExternalCatalog] chunked h5ad export project=#{project.key} " \
        "chunk_cells=#{chunk_cells} out=#{h5ad_abs}"
      )
      stdout, stderr, status = Open3.capture3(*cmd)
      unless status.success?
        detail = [stderr, stdout].map(&:to_s).map(&:strip).reject(&:blank?).first
        raise Error,
              "chunked h5ad export failed for project=#{project.key}: " \
              "#{detail.presence || "exit=#{status.exitstatus}"}"
      end
      unless h5ad_abs.exist? && h5ad_abs.size.positive?
        raise Error, "chunked h5ad missing after export project=#{project.key} path=#{h5ad_abs}"
      end

      @logger.info(
        "[ExternalCatalog] chunked h5ad ready project=#{project.key} " \
        "bytes=#{h5ad_abs.size} run_dir=#{run_dir}"
      )
      h5ad_abs.to_s
    end

    def validate_h5ad_or_raise!(project)
      loom_path = project_loom_path(project)
      raise Error, "No loom file for h5ad validation project=#{project.key}" if loom_path.blank?

      project_dir = Basic.project_user_dir(project)
      loom_pn = Pathname.new(loom_path)
      loom_rel =
        if loom_pn.to_s.start_with?(project_dir.to_s)
          loom_pn.relative_path_from(project_dir).to_s
        else
          LOOM_REL
        end
      h5ad_abs = project_dir + Basic.h5ad_rel_path_for_loom(loom_rel)
      unless h5ad_abs.exist? && h5ad_abs.size.positive?
        raise Error, "H5AD not found for validation project=#{project.key} path=#{h5ad_abs}"
      end

      @logger.info("[ExternalCatalog] scFAIR h5ad validation project=#{project.key} path=#{h5ad_abs}")
      result = CompliancePipeline.validate_project_h5ad(h5ad_abs.to_s, project, logger: @logger)
      raise_if_scfair_issues!(result, kind: 'h5ad', project: project)

      @logger.info("[ExternalCatalog] scFAIR h5ad clean project=#{project.key}")
      result
    end

    # Errors always fail the import. Warnings fail unless allow_scfair_warnings.
    def raise_if_scfair_issues!(result, kind:, project:)
      errors = Array(result.errors)
      warnings = Array(result.warnings)
      has_errors = !result.valid? || errors.any?

      if has_errors
        err_sample = errors.first(5).map { |e| format_validation_issue(e) }.join('; ')
        warn_sample = warnings.first(5).map { |w| format_validation_issue(w) }.join('; ')
        parts = [
          "errors=#{errors.size}" + (err_sample.present? ? ": #{err_sample}" : ''),
          "warnings=#{warnings.size}" + (warn_sample.present? ? ": #{warn_sample}" : '')
        ]
        raise Error,
              "scFAIR #{kind} validation failed for project=#{project.key} #{parts.join(' ')}"
      end

      return if warnings.empty?

      warn_sample = warnings.first(5).map { |w| format_validation_issue(w) }.join('; ')
      detail = "warnings=#{warnings.size}" + (warn_sample.present? ? ": #{warn_sample}" : '')
      unless @allow_scfair_warnings
        raise Error,
              "scFAIR #{kind} validation failed for project=#{project.key} #{detail}"
      end

      @logger.warn(
        "[ExternalCatalog] scFAIR #{kind} warnings allowed project=#{project.key} #{detail}"
      )
    end

    def format_validation_issue(issue)
      case issue
      when Hash
        field = issue[:field] || issue['field']
        message = issue[:message] || issue['message'] || issue.inspect
        field.present? ? "#{field}: #{message}" : message.to_s
      else
        issue.to_s
      end
    end

    def visualization_available?(project)
      Annot.light.where(project_id: project.id)
           .where.not(filepath: nil)
           .where(dim: 1)
           .where('nber_rows >= ?', 2)
           .exists?
    end

    def finalize_project_visibility!(project)
      project.reload
      unless visualization_available?(project)
        @logger.info("[ExternalCatalog] skip landing/public project=#{project.key}: no visualization embeddings")
        return
      end

      create_landing_visualization_checkpoint!(project)
      mark_pipeline!(visualization_checkpoint: true) if landing_visualization_checkpoint?(project)

      if @skip_publish
        @logger.info("[ExternalCatalog] skip public project=#{project.key}: SKIP_PUBLISH")
        return
      end

      can_publish, reason = project.can_be_public?
      unless can_publish
        @logger.info("[ExternalCatalog] skip public project=#{project.key}: #{reason}")
        return
      end

      if project.public?
        @logger.info("[ExternalCatalog] already public project=#{project.key} public_id=#{project.public_id}")
        return
      end

      if project.sandbox?
        @logger.info("[ExternalCatalog] skip public project=#{project.key}: sandbox project")
        return
      end

      Basic.refresh_analysis_pipeline_for_project(@logger, project)

      project.public_id = (Project.maximum(:public_id) || 0) + 1 if project.public_id.nil?
      project.public = true
      project.public_at = Time.current
      project.save!
      @logger.info(
        "[ExternalCatalog] made public project=#{project.key} public_id=#{project.public_id}"
      )
    end

    def create_landing_visualization_checkpoint!(project)
      embedding = prefer_embedding_annot(project)
      unless embedding
        @logger.info("[ExternalCatalog] skip landing checkpoint project=#{project.key}: no embedding annot")
        return
      end

      coloring = find_cell_type_annot(project, filepath: embedding.filepath)
      unless coloring
        @logger.info(
          "[ExternalCatalog] skip landing checkpoint project=#{project.key}: " \
          "no cell_type metadata on loom=#{embedding.filepath}"
        )
        return
      end

      loom_file = embedding.filepath
      state = landing_checkpoint_state(embedding: embedding, coloring: coloring, loom_file: loom_file)
      label_font = state.dig('display', 'labelFontSizeMode')
      label_size = state.dig('display', 'labelFontSize')
      title = landing_checkpoint_title_for(embedding)

      Checkpoint.transaction do
        project.checkpoints.visualization.where(is_landing_page: true).update_all(is_landing_page: false)

        checkpoint = find_existing_landing_checkpoint(project, title: title) ||
                     project.checkpoints.visualization.new
        checkpoint.title = title
        checkpoint.user = project.user
        checkpoint.kind = Checkpoint::KIND_VISUALIZATION
        checkpoint.run_id = nil
        checkpoint.state = state
        checkpoint.comments = checkpoint.comments.presence || []
        checkpoint.is_landing_page = true
        checkpoint.save!
        @logger.info(
          "[ExternalCatalog] landing checkpoint project=#{project.key} " \
          "checkpoint_id=#{checkpoint.id} title=#{title.inspect} " \
          "emb=#{embedding.id}(#{embedding.name}) " \
          "color=#{coloring.id}(#{coloring.name}) labels=on " \
          "labelFont=#{label_font}:#{label_size}"
        )
        true
      end
    end

    def landing_visualization_checkpoint?(project)
      project.checkpoints.visualization.where(is_landing_page: true).exists?
    end

    def h5ad_export_ready?(project)
      loom_rel = LOOM_REL
      loom_abs = project_loom_path(project)
      return false if loom_abs.blank?

      project_dir = Basic.project_user_dir(project)
      loom_pn = Pathname.new(loom_abs)
      loom_rel =
        if loom_pn.to_s.start_with?(project_dir.to_s)
          loom_pn.relative_path_from(project_dir).to_s
        else
          LOOM_REL
        end
      Basic.h5ad_export_status(
        project,
        loom_rel,
        run: Basic.latest_h5ad_export_run(project, loom_rel)
      ) == 'ready'
    rescue StandardError
      false
    end

    def visualization_embedding_annots(project)
      matrices_by_filepath = Annot.light
                                  .where(project_id: project.id, name: '/matrix')
                                  .index_by(&:filepath)

      Annot.light
           .where(project_id: project.id, dim: 1)
           .where('nber_rows >= ?', 2)
           .where.not(filepath: nil)
           .to_a
           .select do |annot|
             matrix = matrices_by_filepath[annot.filepath]
             annot.plottable_embedding?(
               matrix_nber_rows: matrix&.nber_rows,
               matrix_nber_cols: matrix&.nber_cols
             )
           end
    end

    def prefer_embedding_annot(project)
      annots = visualization_embedding_annots(project)
      return nil if annots.empty?

      preferred = pick_ranked_embedding(annots, PREFERRED_EMBEDDING_METHODS)
      return preferred if preferred

      fallback = annots.min_by { |annot| embedding_fallback_sort_key(annot) }
      @logger.info(
        "[ExternalCatalog] no ranked embedding project=#{project.key}; " \
        "using first embedding annot=#{fallback.id}(#{fallback.name})"
      )
      fallback
    end

    def pick_ranked_embedding(annots, methods)
      ranked = annots.select { |annot| methods.include?(detect_embedding_method(annot.name)) }
      return nil if ranked.empty?

      method_order = methods.each_with_index.to_h
      ranked.min_by do |annot|
        method_rank = method_order.fetch(detect_embedding_method(annot.name), methods.size)
        [method_rank, *embedding_fallback_sort_key(annot)]
      end
    end

    def embedding_fallback_sort_key(annot)
      parsing_rank = annot.filepath.to_s.match?(%r{(^|/)parsing(/|$)}) ? 0 : 1
      cell_count = -(annot.nber_cols.to_i)
      [parsing_rank, cell_count, annot.id]
    end

    def detect_embedding_method(name)
      text = name.to_s
      return :umap if text.match?(/(?:\b|_)umap(?:\b|_)/i)
      return :tsne if text.match?(/(?:\b|_)(?:tsne|t_sne|t-sne)(?:\b|_)/i)
      return :pca if text.match?(/(?:\b|_)pca(?:\b|_)/i)
      return :spatial if spatial_embedding_name?(text)

      nil
    end

    def spatial_embedding_name?(name)
      text = name.to_s
      base = text.split('/').last.to_s
      base.match?(/\Aspatial\z/i)
    end

    def embedding_method_label(name)
      method = detect_embedding_method(name)
      EMBEDDING_METHOD_LABELS[method] || 'Scatter plot'
    end

    def landing_checkpoint_title_for(embedding)
      "#{embedding_method_label(embedding.name)}#{LANDING_CHECKPOINT_TITLE_SUFFIX}"
    end

    def find_existing_landing_checkpoint(project, title:)
      known_titles = (
        EMBEDDING_METHOD_LABELS.values.map { |label| "#{label}#{LANDING_CHECKPOINT_TITLE_SUFFIX}" } +
        LEGACY_LANDING_CHECKPOINT_TITLES +
        [title]
      ).uniq

      project.checkpoints.visualization.where(title: known_titles).order(:id).first
    end

    def find_cell_type_annot(project, filepath:)
      scope = Annot.light
                   .where(project_id: project.id, filepath: filepath, dim: 1, nber_rows: 1)
                   .where("name ILIKE ?", "%cell_type%")
                   .where.not("name ILIKE ?", "%ontology%")

      exact = scope.find { |a| a.name.to_s.downcase == '/col_attrs/cell_type' }
      return exact if exact

      preferred = scope.find do |a|
        base = a.name.to_s.split('/').last.to_s.downcase.tr(' ', '_')
        base == 'cell_type'
      end
      return preferred if preferred

      scope.min_by(&:id)
    end

    def landing_checkpoint_state(embedding:, coloring:, loom_file:)
      label_font = landing_label_font_settings(coloring)

      {
        'version' => 1,
        'loomFile' => loom_file,
        'embedding' => {
          'id' => embedding.id.to_s,
          'loomFile' => loom_file,
          'dim_x' => 1,
          'dim_y' => 2
        },
        'visualizationEmbedding' => {
          'id' => embedding.id.to_s,
          'loomFile' => loom_file,
          'name' => embedding.name,
          'dimension' => nil,
          'dim_x' => 1,
          'dim_y' => 2
        },
        'matrix' => {
          'layer' => nil,
          'annotId' => nil
        },
        'coloring' => {
          'metadataId' => coloring.id.to_s,
          'geneSetItem' => nil,
          'categoryColorOverrides' => {},
          'customColorRange' => nil,
          'currentColorScheme' => nil,
          'gradientScale' => 'normal',
          'metadataGradients' => {},
          'history' => []
        },
        'filters' => {
          'selectedCategories' => {},
          'selectedRanges' => {},
          'metadataFilterSwitches' => {},
          'geneFilterSwitches' => {},
          'globalFiltersEnabled' => true
        },
        'adaptColorRangeByMetadataId' => {},
        'axes' => { 'x' => nil, 'y' => nil },
        'foldState' => {
          'metadata' => { coloring.id.to_s => true },
          'genes' => {}
        },
        'panelScroll' => {},
        'bottomRightPanel' => nil,
        'genes' => { 'tags' => [] },
        'display' => {
          'pointSize' => nil,
          'categoryOrder' => 'largest-first',
          'numericalOrder' => 'negative-to-positive',
          'histogramScale' => 'normal',
          'histogramIgnoreZeros' => true,
          'metadataHistogramOptions' => {},
          'showGrid' => true,
          'showAxes' => true,
          'showCategories' => true,
          'showLabelBoxes' => true,
          'labelFontSizeMode' => label_font[:mode],
          'labelFontSize' => label_font[:size],
          'truncateLongLabels' => false,
          'freezeMovedLabels' => true,
          'labelPlacementMode' => 'avoid-collisions',
          'manualLabelLocks' => {}
        },
        'customPlotWindow' => nil,
        'interaction' => {
          'mode' => 'pick',
          'bounds' => nil
        },
        'selection' => {
          'selectedCells' => [],
          'activeTab' => 'gene-sets'
        }
      }
    end

    # Matches visualization UI: Small = 10 with manual mode.
    LANDING_LABEL_FONT_SMALL_SIZE = 10
    LANDING_LABEL_MAX_LENGTH_FOR_DEFAULT_SIZE = 15

    def landing_label_font_settings(coloring)
      max_len = max_category_label_length(coloring)
      if max_len > LANDING_LABEL_MAX_LENGTH_FOR_DEFAULT_SIZE
        { mode: 'manual', size: LANDING_LABEL_FONT_SMALL_SIZE }
      else
        { mode: 'auto', size: 12 }
      end
    end

    def max_category_label_length(annot)
      labels = category_labels_for_font_size(annot)
      return 0 if labels.empty?

      labels.map { |label| label.to_s.length }.max
    end

    def category_labels_for_font_size(annot)
      if annot.categories_json.present?
        parsed = JSON.parse(annot.categories_json)
        if parsed.is_a?(Hash) && parsed.any?
          return parsed.keys.map(&:to_s)
        end
        if parsed.is_a?(Array) && parsed.any?
          return parsed.map(&:to_s)
        end
      end

      annot.distinct_category_labels_from_list_cat_json
    end

    def archive_project!(project)
      raise Error, 'Archive callback not configured' unless @archiver

      @logger.info("[ExternalCatalog] archive project=#{project.key}")
      result = @archiver.call(project)
      if result == :failed
        raise Error, "Archive failed for project=#{project.key}"
      end
      @logger.info("[ExternalCatalog] archive result=#{result} project=#{project.key}")
      result
    end
  end
end
