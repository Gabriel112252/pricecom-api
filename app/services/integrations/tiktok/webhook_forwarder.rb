module Integrations
  module Tiktok
    # Relays selected TikTok Shop webhooks to the external devoluções system.
    #
    # The TikTok app (Pricecom, one callback URL per app) delivers every
    # topic to Pricecom; the devoluções system can't receive them directly,
    # so return/cancellation/authorization events are re-sent, signed with
    # our own secret, to DEVOLUCOES_WEBHOOK_URL. Forwarding is off unless
    # both DEVOLUCOES_WEBHOOK_URL and DEVOLUCOES_WEBHOOK_SECRET are set.
    #
    # Signature sent: X-Pricecom-Signature: sha256=<hex HMAC-SHA256 of
    # "<X-Pricecom-Timestamp>.<raw body>" keyed by DEVOLUCOES_WEBHOOK_SECRET>.
    class WebhookForwarder
      class DeliveryError < StandardError; end

      # Numeric `type` → name, CONFIRMED against the Partner Center webhook
      # pages (2026-12-21): (6) Seller deauthorization, (7) Upcoming
      # authorization expiration, (11) Cancellation status change, (12)
      # Return status change, (1) Order status change.
      EVENT_NAMES = {
        1 => "tiktok_type_1_order_status_change",
        6 => "seller_deauthorization",
        7 => "upcoming_authorization_expiration",
        11 => "cancellation_status_change",
        12 => "return_status_change"
      }.freeze
      FORWARDED_TYPES = [ 6, 7, 11, 12 ].freeze
      TIMEOUT_SECONDS = 10

      def self.event_name(type)
        EVENT_NAMES.fetch(type.to_i, "tiktok_type_#{type.to_i}")
      end

      def self.configured?
        ENV["DEVOLUCOES_WEBHOOK_URL"].present? && ENV["DEVOLUCOES_WEBHOOK_SECRET"].present?
      end

      def self.forwardable?(event)
        event.provider.to_s.casecmp?("tiktok") &&
          event.payload.is_a?(Hash) &&
          FORWARDED_TYPES.include?(event.payload["type"])
      end

      def self.enqueue(event)
        return unless forwardable?(event) && configured?

        Integrations::Tiktok::WebhookForwardJob.perform_later(event.id)
      rescue => e
        # Never turn an accepted TikTok webhook into a 500 because of the relay.
        Rails.logger.error("[Tiktok::WebhookForwarder] enqueue failed for event #{event&.id}: #{e.message}")
      end

      def self.signature(secret, timestamp, body)
        "sha256=#{OpenSSL::HMAC.hexdigest('sha256', secret, "#{timestamp}.#{body}")}"
      end

      def initialize(event, url: ENV["DEVOLUCOES_WEBHOOK_URL"], secret: ENV["DEVOLUCOES_WEBHOOK_SECRET"])
        @event = event
        @url = url
        @secret = secret
      end

      def body
        payload = @event.payload
        {
          source: "pricecom",
          provider: "tiktok",
          event: self.class.event_name(payload["type"]),
          tiktok_type: payload["type"],
          tts_notification_id: payload["tts_notification_id"]&.to_s,
          shop_id: payload["shop_id"]&.to_s,
          timestamp: payload["timestamp"],
          data: payload["data"] || {},
          pricecom_event_id: @event.id,
          received_at: @event.received_at&.iso8601
        }
      end

      # Raises DeliveryError on a non-2xx answer so the job retries.
      def deliver!
        raise DeliveryError, "DEVOLUCOES_WEBHOOK_URL/SECRET ausentes" if @url.blank? || @secret.blank?

        raw = JSON.generate(body)
        timestamp = Time.now.to_i.to_s
        response = Faraday.new(request: { timeout: TIMEOUT_SECONDS, open_timeout: TIMEOUT_SECONDS }).post(@url) do |req|
          req.headers["Content-Type"] = "application/json"
          req.headers["User-Agent"] = "Pricecom-Webhook-Relay/1"
          req.headers["X-Pricecom-Event"] = body[:event]
          req.headers["X-Pricecom-Delivery"] = @event.id.to_s
          req.headers["X-Pricecom-Timestamp"] = timestamp
          req.headers["X-Pricecom-Signature"] = self.class.signature(@secret, timestamp, raw)
          req.body = raw
        end

        unless response.status.between?(200, 299)
          raise DeliveryError, "devoluções respondeu HTTP #{response.status}: #{response.body.to_s[0, 200]}"
        end

        response.status
      end
    end
  end
end
