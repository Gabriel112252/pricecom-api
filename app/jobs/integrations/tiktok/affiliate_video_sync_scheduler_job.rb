module Integrations
  module Tiktok
    # Dispatcher for config/schedule.yml's tiktok_affiliate_video_sync_dispatch
    # (daily at 7:00 São Paulo since 2026-11-25, after the first real run on
    # Hidrabene came out clean). One AffiliateVideoSyncJob per active TikTok
    # credential.
    class AffiliateVideoSyncSchedulerJob < ApplicationJob
      queue_as :integrations

      # Only each tenant's original store: creators and videos are stored per
      # channel, not per store, so a second store would mix into its lists.
      def perform
        ChannelCredential.active.where(channel: "tiktok").find_each do |credential|
          next unless credential == ChannelCredential.primary_for(tenant: credential.tenant, channel: "tiktok")

          AffiliateVideoSyncJob.perform_later(credential.id)
        end
      end
    end
  end
end
