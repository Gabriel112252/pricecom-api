module Integrations
  module Tiktok
    # Fired by sidekiq-cron (config/schedule.yml): one TokenRefreshJob per
    # TikTok connection that went through OAuth. Connections in "error" are
    # included on purpose — an expired access_token with a valid
    # refresh_token is exactly what this repairs.
    class TokenRefreshSchedulerJob < ApplicationJob
      queue_as :integrations

      def perform
        ChannelCredential.where(channel: "tiktok").find_each do |credential|
          next if credential.credentials.to_h["refresh_token"].blank?

          TokenRefreshJob.perform_later(credential.id)
        end
      end
    end
  end
end
