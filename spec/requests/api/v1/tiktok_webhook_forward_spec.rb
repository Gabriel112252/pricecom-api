require "rails_helper"

RSpec.describe "TikTok webhooks → devoluções relay", type: :request do
  let(:tenant) { Tenant.create!(name: "Loja TikTok", slug: "tiktok-relay-#{SecureRandom.hex(4)}") }
  let!(:credential) do
    tenant.channel_credentials.create!(
      channel: "tiktok", status: "active",
      credentials: { app_key: "abcdef", app_secret: "123", access_token: "tok", shop_id: "7494049642642441621" }
    )
  end
  let(:return_body) do
    '{"type":12,"tts_notification_id":"7327112393057371910","shop_id":"7494049642642441621","timestamp":1644412885,' \
      '"data":{"order_id":"576486316948490001","return_role":"BUYER","return_type":"REFUND",' \
      '"return_status":"RETURN_OR_REFUND_REQUEST_PENDING","return_id":"576486316948490001","create_time":1627587600,"update_time":1644412885}}'
  end

  around do |example|
    original_adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :test
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear
    old_env = ENV.to_h.slice("DEVOLUCOES_WEBHOOK_URL", "DEVOLUCOES_WEBHOOK_SECRET")
    ENV["DEVOLUCOES_WEBHOOK_URL"] = "https://devolucoes.example/webhooks/tiktok"
    ENV["DEVOLUCOES_WEBHOOK_SECRET"] = "relay-secret"
    example.run
  ensure
    ENV.delete("DEVOLUCOES_WEBHOOK_URL")
    ENV.delete("DEVOLUCOES_WEBHOOK_SECRET")
    old_env&.each { |k, v| ENV[k] = v }
    ActiveJob::Base.queue_adapter = original_adapter
  end

  def tiktok_signature(body, app_key: "abcdef", app_secret: "123")
    OpenSSL::HMAC.hexdigest("sha256", app_secret, "#{app_key}#{body}")
  end

  def post_tiktok(body, headers: {}, query: "")
    post "/api/v1/webhooks/tiktok#{query}", params: body,
      headers: { "Content-Type" => "application/json", "Authorization" => tiktok_signature(body) }.merge(headers)
  end

  def forward_jobs
    ActiveJob::Base.queue_adapter.enqueued_jobs.select { |j| j[:job] == Integrations::Tiktok::WebhookForwardJob }
  end

  it "matches the signature vector from TikTok's webhook docs" do
    doc_body = '{"type":1,"tts_notification_id":"7380066284010030890","shop_id":"7495540735365777507","timestamp":1718305585,' \
      '"data":{"is_on_hold_order":true,"order_id":"576653688135258178","order_status":"UNPAID","update_time":1718305585}}'
    expect(tiktok_signature(doc_body)).to eq("5dec0f11ec2f6783b8deee53c9ffbf8d024302f7c7e7fa55a35d17629031ac05")
  end

  it "accepts TikTok's real signature with no tenant slug (found by shop_id) and queues the relay once" do
    post_tiktok(return_body)

    expect(response).to have_http_status(:accepted)
    event = IntegrationEvent.find(response.parsed_body["id"])
    expect(event.event_type).to eq("return_status_change")
    expect(event.external_id).to eq("7327112393057371910")
    expect(event.channel_credential_id).to eq(credential.id)
    expect(forward_jobs.size).to eq(1)

    # TikTok retrying the same notification is not relayed twice.
    post_tiktok(return_body)
    expect(response).to have_http_status(:accepted)
    expect(forward_jobs.size).to eq(1)
  end

  it "also works with the tenant slug in the URL" do
    post_tiktok(return_body, query: "?tenant_slug=#{tenant.slug}")
    expect(response).to have_http_status(:accepted)
  end

  it "rejects a wrong signature and relays nothing" do
    post_tiktok(return_body, headers: { "Authorization" => tiktok_signature(return_body, app_secret: "outro") })
    expect(response).to have_http_status(:unauthorized)
    expect(forward_jobs).to be_empty
  end

  it "rejects an unknown shop_id without a slug" do
    other = return_body.sub("7494049642642441621", "1")
    post_tiktok(other)
    expect(response).to have_http_status(:bad_request)
  end

  it "relays cancellation (11), deauthorization (6) and expiration (7), but not order status (1)" do
    [ 11, 6, 7, 1 ].each_with_index do |type, i|
      body = %({"type":#{type},"tts_notification_id":"9#{i}","shop_id":"7494049642642441621","timestamp":1,"data":{}})
      post_tiktok(body)
      expect(response).to have_http_status(:accepted)
    end
    expect(forward_jobs.size).to eq(3)
  end

  it "relays nothing when the destination isn't configured" do
    ENV.delete("DEVOLUCOES_WEBHOOK_SECRET")
    post_tiktok(return_body)
    expect(response).to have_http_status(:accepted)
    expect(forward_jobs).to be_empty
  end

  describe Integrations::Tiktok::WebhookForwardJob do
    let(:event) do
      tenant.integration_events.create!(
        provider: "tiktok", event_type: "return_status_change", external_id: "7327112393057371910",
        external_type: "unknown", status: "pending", payload: JSON.parse(return_body),
        headers: {}, metadata: {}, received_at: Time.zone.parse("2026-12-21 10:00:00 -03:00"),
        channel_credential: credential
      )
    end

    it "posts the signed relay body and stamps the event" do
      travel_to Time.zone.at(1_766_300_000) do
        stub = stub_request(:post, "https://devolucoes.example/webhooks/tiktok").with do |req|
          raw = req.body
          parsed = JSON.parse(raw)
          expected_sig = "sha256=" + OpenSSL::HMAC.hexdigest("sha256", "relay-secret", "1766300000.#{raw}")
          req.headers["X-Pricecom-Signature"] == expected_sig &&
            req.headers["X-Pricecom-Timestamp"] == "1766300000" &&
            req.headers["X-Pricecom-Event"] == "return_status_change" &&
            req.headers["X-Pricecom-Delivery"] == event.id.to_s &&
            parsed["event"] == "return_status_change" &&
            parsed["tiktok_type"] == 12 &&
            parsed["tts_notification_id"] == "7327112393057371910" &&
            parsed["data"]["return_id"] == "576486316948490001" &&
            parsed["pricecom_event_id"] == event.id
        end.to_return(status: 200, body: "ok")

        described_class.perform_now(event.id)

        expect(stub).to have_been_requested
        expect(event.reload.metadata.dig("devolucoes_forward", "state")).to eq("entregue")
      end
    end

    it "raises (so the job retries) when the receiver answers non-2xx" do
      stub_request(:post, "https://devolucoes.example/webhooks/tiktok").to_return(status: 503)
      expect {
        Integrations::Tiktok::WebhookForwarder.new(event).deliver!
      }.to raise_error(Integrations::Tiktok::WebhookForwarder::DeliveryError, /503/)
    end
  end
end
