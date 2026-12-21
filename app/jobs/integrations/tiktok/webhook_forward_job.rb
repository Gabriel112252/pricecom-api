module Integrations
  module Tiktok
    # Delivers one TikTok webhook to the devoluções system (see
    # WebhookForwarder). Retries with growing waits (~10 tries over a few
    # hours) when the receiver is down; the outcome is stamped on the
    # IntegrationEvent's metadata ("devolucoes_forward").
    class WebhookForwardJob < ApplicationJob
      queue_as :integrations

      retry_on WebhookForwarder::DeliveryError, Faraday::Error,
        wait: :polynomially_longer, attempts: 10 do |job, error|
        job.send(:stamp, IntegrationEvent.find_by(id: job.arguments.first), "falhou", error.message)
      end

      def perform(event_id)
        event = IntegrationEvent.find_by(id: event_id)
        return unless event && WebhookForwarder.forwardable?(event)

        status = WebhookForwarder.new(event).deliver!
        stamp(event, "entregue", "HTTP #{status}")
      end

      private

      def stamp(event, state, detail)
        return unless event

        event.update_columns(
          metadata: event.metadata.to_h.merge(
            "devolucoes_forward" => { "state" => state, "detail" => detail.to_s[0, 300], "at" => Time.current.iso8601 }
          )
        )
      end
    end
  end
end
