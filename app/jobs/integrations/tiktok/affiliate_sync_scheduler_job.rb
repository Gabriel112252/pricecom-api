module Integrations
  module Tiktok
    # Dispatcher for config/schedule.yml's tiktok_affiliate_sync_dispatch
    # (currently commented out — see that file). One AffiliateSyncJob per
    # active TikTok credential; AffiliateSyncLock prevents concurrent runs
    # per credential.
    class AffiliateSyncSchedulerJob < ApplicationJob
      queue_as :integrations

      # Only each tenant's original store: creators and videos are stored per
      # channel, not per store, so a second store would mix into its lists.
      def perform
        ChannelCredential.active.where(channel: "tiktok").find_each do |credential|
          next unless credential == ChannelCredential.primary_for(tenant: credential.tenant, channel: "tiktok")

          AffiliateSyncJob.perform_later(credential.id)
        end
      end
    end
  end
end
