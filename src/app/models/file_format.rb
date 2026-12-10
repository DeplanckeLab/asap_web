class FileFormat < ApplicationRecord
  scope :ordered, -> { order(Arel.sql("LOWER(name) ASC")) }

  # Upload formats read by the v8 preparsing and parsing (preparse.v8.py / parse.v8.py) that the file_formats table
  # may not list yet. The upload form and the file format page use these values for a format without a row; a row
  # with the same name wins. Colours from the Okabe-Ito palette.
  BUILT_IN = {
    'ZARR' => { label: 'ZARR', color: '#0072B2', ext: 'zarr.zip', introduced_in_version_id: 8,
                description: 'AnnData-Zarr store archived as one .zarr.zip file' },
    'H5MU' => { label: 'H5MU', color: '#CC79A7', ext: 'h5mu', introduced_in_version_id: 8,
                description: 'MuData file; ASAP imports its RNA modality' }
  }.freeze

  # Unsaved FileFormat for a BUILT_IN name, or nil.
  def self.built_in(name)
    key = name.to_s.upcase
    attrs = BUILT_IN[key]
    attrs && new(attrs.merge(name: key))
  end

  # The given formats, plus the BUILT_IN ones none of them is named after.
  def self.with_built_in(formats)
    list = formats.to_a
    names = list.map { |ff| ff.name.to_s.upcase }
    list + (BUILT_IN.keys - names).map { |name| built_in(name) }
  end

  def display_label
    label.presence || name
  end
end
