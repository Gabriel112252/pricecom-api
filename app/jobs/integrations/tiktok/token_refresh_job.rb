module Integrations
  module Tiktok
    # Keeps a TikTok Shop connection's access_token alive. TikTok's
    # access_token lasts ~7 days and Pricecom never renewed it: it expired
    # on 2026-12-03 and only came back with a manual reconnect. The
    # refresh_token lasts far longer, so this renews the access_token once
    # it is within REFRESH_WINDOW of expiring.
    #
    # Pricecom is the ONLY system that may refresh this token (the
    # devoluções system reads through Pricecom's API, never TikTok's): two
    # refreshers would invalidate each other's tokens.
    class TokenRefreshJob < ApplicationJob
      queue_as :integrations

      REFRESH_WINDOW = 2.days

      retry_on Faraday::Error, Integrations::ApiError, wait: 5.minutes, attempts: 5

      def perform(channel_credential_id, force: false)
        credential = ChannelCredential.find_by(id: channel_credential_id, channel: "tiktok")
        return unless credential

        # Row lock: two overlapping runs must not both spend the refresh_token.
        credential.with_lock do
          stored = credential.credentials.to_h
          return if stored["refresh_token"].blank? || stored["app_key"].blank? || stored["app_secret"].blank?
          return unless force || expiring?(stored["access_token_expire_in"])

          started_at = Time.current
          begin
            data = Integrations::TiktokOauthTokenClient
              .new(app_key: stored["app_key"], app_secret: stored["app_secret"])
              .refresh(refresh_token: stored["refresh_token"])
            raise Integrations::ApiError, "TikTok OAuth refresh: resposta sem access_token" if data["access_token"].blank?

            credential.credentials = stored.merge(
              "access_token" => data["access_token"],
              "access_token_expire_in" => data["access_token_expire_in"],
              "refresh_token" => data["refresh_token"].presence || stored["refresh_token"],
              "refresh_token_expire_in" => data["refresh_token_expire_in"] || stored["refresh_token_expire_in"],
              "granted_scopes" => data["granted_scopes"] || stored["granted_scopes"],
              "token_refreshed_at" => Time.current.iso8601
            ).compact
            credential.status = "active" if credential.status == "error"
            credential.save!
            log(credential, started_at, "success", nil, expires_at: data["access_token_expire_in"])
          rescue Integrations::AuthenticationError => e
            # Only a reconnect in the Pricecom Hub fixes a rejected
            # refresh_token; say so where the integrations screen shows it.
            credential.update!(status: "error")
            log(credential, started_at, "error", e.message)
          rescue Faraday::Error, Integrations::ApiError => e
            log(credential, started_at, "error", e.message)
            raise
          end
        end
      end

      private

      def expiring?(expire_in)
        return true if expire_in.blank?

        Time.zone.at(expire_in.to_i) <= REFRESH_WINDOW.from_now
      end

      def log(credential, started_at, status, error, metadata = {})
        IntegrationSyncLog.create!(
          tenant: credential.tenant,
          channel_credential: credential,
          direction: "outbound",
          action: "tiktok_token_refresh",
          status: status,
          error_message: error,
          started_at: started_at,
          finished_at: Time.current,
          metadata: { channel: "tiktok", channel_credential_id: credential.id }.merge(metadata)
        )
      rescue => e
        Rails.logger.error("[Tiktok::TokenRefreshJob] log failed: #{e.message}")
      end
    end
  end
end
