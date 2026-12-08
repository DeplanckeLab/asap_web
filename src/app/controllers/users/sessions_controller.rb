# frozen_string_literal: true

module Users
  # Devise sign-in with a per-IP limit on attempts (password guessing). Counts live in Rails.cache.
  #
  # Configuration: SIGN_IN_ATTEMPT_LIMIT attempts (default 10) per SIGN_IN_ATTEMPT_WINDOW_SEC
  # seconds (default 300) and client address.
  class SessionsController < Devise::SessionsController
    # Store for the attempt counters; nil means Rails.cache (tests set a MemoryStore).
    class_attribute :attempts_store, default: nil

    before_action :throttle_sign_in_attempts!, only: :create

    def self.attempt_limit
      Integer(ENV.fetch('SIGN_IN_ATTEMPT_LIMIT', '10'))
    end

    def self.attempt_window
      Integer(ENV.fetch('SIGN_IN_ATTEMPT_WINDOW_SEC', '300'))
    end

    private

    def throttle_sign_in_attempts!
      ip = request_creator_ip.presence || request.remote_ip
      return if ip.blank?

      RequestRateLimit.hit!('sign_in', ip, limit: self.class.attempt_limit, window: self.class.attempt_window,
                                         store: attempts_store || Rails.cache, message: 'Too many sign-in attempts.')
    rescue RequestRateLimit::Exceeded => e
      Rails.logger.warn("[Users::SessionsController] sign-in attempts limited for #{ip}")
      retry_after = e.retry_after
      message = "Too many sign-in attempts. Try again in #{(retry_after / 60.0).ceil} minute(s)."
      response.set_header('Retry-After', retry_after.to_s)
      respond_to do |format|
        format.json { render json: { error: message }, status: :too_many_requests }
        format.any do
          flash[:alert] = message
          redirect_to new_user_session_path, status: :see_other
        end
      end
    end
  end
end
