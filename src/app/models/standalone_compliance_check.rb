# frozen_string_literal: true

class StandaloneComplianceCheck < ApplicationRecord
  STATUSES = %w[completed failed].freeze
  ORIGIN_FILTERS = %w[user admin all].freeze
  DEFAULT_ORIGIN_FILTER = 'user'
  # result_json key of the optional ATAC fragments file checked with the dataset: { 'url', 'filename' }
  # (StandaloneComplianceCheckRecorder); absent when the check had none.
  FRAGMENTS_INPUT_KEY = 'fragments_input'

  belongs_to :user, optional: true
  belongs_to :fu, optional: true, class_name: 'Fu'

  validates :status, inclusion: { in: STATUSES }
  validates :checked_at, presence: true
  validates :result_json, presence: true

  scope :recent, -> { order(checked_at: :desc) }
  scope :passed, -> { where(passed: true) }
  scope :failed_outcome, -> { where(passed: false) }
  scope :admin_runs, -> { where(admin_run: true) }
  scope :user_runs, -> { where(admin_run: false) }
  scope :missing_metadata, -> { where(status: 'completed', metadata_json: nil) }
  # Checks run with this fragments file URL; with a blank URL, checks run without a fragments file.
  scope :with_fragments_url, lambda { |url|
    url = url.to_s.strip.presence
    if url
      where("result_json -> '#{FRAGMENTS_INPUT_KEY}' ->> 'url' = ?", url)
    else
      where("result_json -> '#{FRAGMENTS_INPUT_KEY}' IS NULL")
    end
  }
  # Checks whose source_url matches an external catalog candidate for the portal.
  scope :for_portal_source, lambda { |source|
    key = portal_source_filter(source)
    next all if key.blank?

    where(
      source_url: ExternalCatalogCandidate.where(source: key).where.not(url: [nil, '']).select(:url)
    )
  }

  def self.origin_filter(value)
    key = value.to_s.strip.presence || DEFAULT_ORIGIN_FILTER
    ORIGIN_FILTERS.include?(key) ? key : DEFAULT_ORIGIN_FILTER
  end

  def self.for_origin_filter(value)
    case origin_filter(value)
    when 'admin' then admin_runs
    when 'all' then all
    else user_runs
    end
  end

  # Blank = all portals. Unknown values are ignored (treated as all).
  def self.portal_source_filter(value)
    key = value.to_s.strip.presence
    return nil if key.blank?

    ExternalCatalogCandidate::SOURCES.include?(key) ? key : nil
  end

  # Latest completed admin-run outcome per source_url for catalog list views.
  # Returns { source_url => { id:, passed: } }; missing keys mean not yet validated.
  def self.latest_passed_by_source_url(urls)
    list = Array(urls).map { |u| u.to_s.strip.presence }.compact.uniq
    return {} if list.empty?

    result = {}
    admin_runs.where(source_url: list, status: "completed").order(checked_at: :desc).each do |row|
      next if result.key?(row.source_url)

      result[row.source_url] = { id: row.id, passed: row.passed }
    end
    result
  end

  # Latest check matching exact source_url and/or filename (both ANDed when given), run with the same
  # fragments file URL: a check with a fragments file is not the result of a request without one, and
  # the reverse.
  def self.latest_matching(source_url: nil, filename: nil, fragments_url: nil)
    url = source_url.to_s.strip.presence
    name = filename.to_s.strip.presence
    return none if url.blank? && name.blank?

    scope = recent.with_fragments_url(fragments_url)
    scope = scope.where(source_url: url) if url
    scope = scope.where(filename: name) if name
    scope
  end

  # Checks a lookup by file name (GET /compliance/checks?filename=) may return to this actor: the admin catalog
  # checks (public, as on their detail page) and the actor's own, those of the signed-in user, or for a guest those
  # run in the same browser session (sandbox_key, the session's sandbox key recorded with the check). An admin sees
  # every check. A lookup by source_url is not restricted.
  def self.visible_by_filename_to(user:, sandbox_key:, admin: false)
    return all if admin

    own = if user
            where(user_id: user.id)
          elsif sandbox_key.to_s.strip.present?
            where(user_id: nil, sandbox_key: sandbox_key.to_s.strip)
          end
    own ? admin_runs.or(own) : admin_runs
  end

  def fragments_input
    value = result_json.is_a?(Hash) ? result_json[FRAGMENTS_INPUT_KEY] : nil
    value.is_a?(Hash) ? value : nil
  end

  def fragments_url
    fragments_input&.dig('url').presence
  end

  def fragments_filename
    fragments_input&.dig('filename').presence
  end

  # Completed before facet metadata was recorded: only a re-validation can fill it
  # (files are not kept). Failed checks have no extract to take metadata from.
  def needs_metadata_refresh?
    status == 'completed' && metadata_json.blank?
  end

  def guest?
    user_id.blank?
  end

  # The check's owner: the signed-in user who ran it, or for a guest check the browser session that ran it
  # (sandbox_key). Admin catalog checks have no owner here (they are public anyway).
  def owned_by?(user:, sandbox_key:)
    return user_id == user.id if user && user_id.present?
    return false if user_id.present? || admin_run?

    key = sandbox_key.to_s.strip
    key.present? && sandbox_key_value.present? && ActiveSupport::SecurityUtils.secure_compare(sandbox_key_value, key)
  end

  def shared?
    share_token.present?
  end

  # Creates the share link token once; sharing again returns the same link until it is revoked. Written with SQL and
  # read back from the database: a link is returned only once it is stored. (A Puma worker that loaded this model before
  # the share_token column existed drops the attribute from update! without an error, and returned links that never
  # worked.) Two concurrent requests get the same token: only the first write applies.
  def ensure_share_token!
    stored = self.class.where(id: id).pick(:share_token)
    unless stored
      self.class.where(id: id, share_token: nil)
          .update_all(share_token: SecureRandom.urlsafe_base64(24), updated_at: Time.current)
      stored = self.class.where(id: id).pick(:share_token)
    end
    raise ActiveRecord::ActiveRecordError, "Share link of check #{id} was not stored" if stored.blank?

    sync_share_token_attribute(stored)
    stored
  rescue ActiveRecord::RecordNotUnique
    retry
  end

  def revoke_share_token!
    self.class.where(id: id).update_all(share_token: nil, updated_at: Time.current)
    sync_share_token_attribute(nil)
  end

  def self.find_shared!(token)
    token = token.to_s
    raise ActiveRecord::RecordNotFound if token.length < 20

    find_by!(share_token: token)
  end

  private

  # Sets the in-memory value to the stored one, without marking it as a change to save.
  def sync_share_token_attribute(value)
    return unless has_attribute?(:share_token)

    self[:share_token] = value
    clear_attribute_changes([:share_token])
  end

  def sandbox_key_value
    self[:sandbox_key].to_s.strip
  end
end
