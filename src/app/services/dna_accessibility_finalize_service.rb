# frozen_string_literal: true

# Copies a Fu-staged DNA accessibility asset into the project parsing directory.
# Fragments: dna_accessibility.tsv.bgz
# Tabix index: dna_accessibility.tsv.bgz.tbi
# A fragments file named .tsv.gz (as Cell Ranger names it) is accepted and stored under the same name: its content
# is checked as bgzip (BGZF) by the fragments check, so a plain-gzip file fails there, not here.
class DnaAccessibilityFinalizeService
  ASSETS = {
    'dna_accessibility' => {
      target_name: 'dna_accessibility.tsv.bgz',
      allowed_extensions: %w[.tsv.bgz .tsv.gz],
      label: 'DNA accessibility fragments (.tsv.bgz or .tsv.gz)',
      download_label: 'DNA accessibility (tabix)'
    },
    'dna_accessibility_tbi' => {
      target_name: 'dna_accessibility.tsv.bgz.tbi',
      allowed_extensions: %w[.tsv.bgz.tbi .tsv.gz.tbi],
      label: 'DNA accessibility tabix index (.tsv.bgz.tbi or .tsv.gz.tbi)',
      download_label: 'DNA accessibility index'
    }
  }.freeze
  # Longest first: ".tsv.gz.tbi" is not ".tbi", ".tsv.bgz" is not ".bgz".
  COMPOUND_EXTENSIONS = %w[.tsv.bgz.tbi .tsv.gz.tbi .tsv.bgz .tsv.gz].freeze

  UPLOAD_TYPE_NAMES = ASSETS.keys.freeze
  REL_DIR = 'parsing'

  class Error < StandardError; end

  def self.asset_config_for(upload_type_name)
    ASSETS[upload_type_name.to_s]
  end

  def self.dna_accessibility_upload_type?(upload_type_name)
    ASSETS.key?(upload_type_name.to_s)
  end

  def self.target_names
    ASSETS.values.map { |cfg| cfg[:target_name] }
  end

  # True when every required DNA accessibility asset exists and is non-empty.
  def self.assets_present?(parsing_dir)
    download_assets(parsing_dir).all? { |asset| asset[:present] }
  end

  # Tabix fragments and index as stored under the project parsing directory.
  def self.download_assets(parsing_dir)
    root = parsing_dir.present? ? Pathname.new(parsing_dir.to_s) : nil

    ASSETS.map do |upload_type_name, config|
      filename = config[:target_name]
      path = root&.join(filename)
      present = path&.exist? && path.file? && path.size.positive?
      {
        upload_type_name: upload_type_name,
        filename: filename,
        rel_path: "#{REL_DIR}/#{filename}",
        label: config[:download_label],
        present: present == true,
        size: present ? path.size : 0
      }
    end
  end

  def self.validate_filename!(filename, upload_type_name:)
    config = asset_config_for(upload_type_name)
    raise Error, "Unknown DNA accessibility upload type: #{upload_type_name}" unless config

    ext = extension_for(filename)
    return if config[:allowed_extensions].include?(ext)

    raise Error, "#{config[:label]} must be a #{config[:allowed_extensions].join(' or ')} file"
  end

  def self.extension_for(filename)
    normalized = filename.to_s.downcase
    COMPOUND_EXTENSIONS.find { |ext| normalized.end_with?(ext) } || File.extname(normalized)
  end

  # Extensions accepted for an asset (upload pickers and messages).
  def self.allowed_extensions_for(upload_type_name)
    Array(asset_config_for(upload_type_name)&.dig(:allowed_extensions))
  end

  def self.default_filename_for(upload_type_name)
    asset_config_for(upload_type_name)&.dig(:target_name)
  end

  def initialize(fu:, project:, upload_type_name: nil)
    @fu = fu
    @project = project
    @upload_type_name = upload_type_name.presence || UploadType.name_for(fu&.upload_type)
  end

  def call
    raise Error, 'Upload record is missing' unless @fu
    raise Error, 'Project is required' unless @project

    config = self.class.asset_config_for(@upload_type_name)
    raise Error, "Unknown DNA accessibility upload type: #{@upload_type_name}" unless config

    source = @fu.file_path
    raise Error, 'Uploaded file not found' unless source && File.exist?(source) && File.size(source).positive?

    self.class.validate_filename!(
      @fu.name.presence || @fu.upload_file_name,
      upload_type_name: @upload_type_name
    )

    parsing_dir = @project.data_dir.join('parsing')
    FileUtils.mkdir_p(parsing_dir)
    dest = parsing_dir.join(config[:target_name])
    FileUtils.cp(source, dest)

    @fu.update!(
      status: 'completed',
      project_id: @project.id,
      project_key: @project.key,
      upload_file_size: File.size(source)
    )

    {
      path: dest.to_s,
      size: File.size(dest),
      filename: config[:target_name],
      upload_type_name: @upload_type_name
    }
  end
end
