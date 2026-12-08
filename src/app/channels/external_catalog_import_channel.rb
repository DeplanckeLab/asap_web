# frozen_string_literal: true

require 'env_helpers'

# Progress of one catalog import, for whoever started it (its guest session or signed-in user) and
# admins. Other clients are rejected: snapshots describe someone else's import.
class ExternalCatalogImportChannel < ApplicationCable::Channel
  def subscribed
    candidate = ExternalCatalogCandidate.find_by(id: params[:candidate_id].to_i)
    return reject unless candidate && allowed?(candidate)

    stream_from ExternalCatalog::ImportProgress.stream_name(candidate.id)
    snapshot = ExternalCatalog::ImportProgress.read(candidate.id)
    transmit(snapshot) if snapshot.present?
  end

  def unsubscribed
    # no-op
  end

  private

  def allowed?(candidate)
    return true if admin_user?

    candidate.import_owner?(user: current_user, sandbox_key: sandbox_key)
  end

  def admin_user?
    email = current_user&.email.to_s.strip.downcase
    email.present? && EnvHelpers.email_list('ADMIN_EMAILS').map { |e| e.to_s.strip.downcase }.include?(email)
  end
end
