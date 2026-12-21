require "rails_helper"

RSpec.describe "Devoluções API (TikTok)", type: :request do
  let(:tenant) { Tenant.create!(name: "Loja Devoluções", slug: "devolucoes-#{SecureRandom.hex(4)}") }
  let!(:credential) do
    tenant.channel_credentials.create!(
      channel: "tiktok", status: "active",
      credentials: { app_key: "key", app_secret: "secret", access_token: "tok", shop_cipher: "CIPHER" }
    )
  end
  let(:scopes) { %w[devolucoes:read] }
  let(:key_and_raw) { ApiKey.generate!(tenant: tenant, name: "Sistema de devoluções", scopes: scopes) }
  let(:raw_key) { key_and_raw.last }
  let(:returns_fixture) { File.read(Rails.root.join("spec/fixtures/integrations/tiktok_returns.json")) }

  def get_api(path, params: {}, key: raw_key)
    headers = key ? { "X-Api-Key" => key } : {}
    get "/api/devolucoes/v1#{path}", params: params, headers: headers
  end

  def stub_returns_search(body: returns_fixture)
    stub_request(:post, %r{\Ahttps://open-api\.tiktokglobalshop\.com/return_refund/202309/returns/search})
      .to_return(status: 200, body: body, headers: { "Content-Type" => "application/json" })
  end

  describe "authentication" do
    it "rejects a request without X-Api-Key" do
      get_api("/tiktok/returns", key: nil)
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body.dig("error", "code")).to eq("chave_invalida")
    end

    it "rejects an unknown key" do
      get_api("/tiktok/returns", key: "pcd_nao-existe")
      expect(response).to have_http_status(:unauthorized)
    end

    it "rejects a revoked key" do
      key_and_raw.first.revoke!
      get_api("/tiktok/returns")
      expect(response).to have_http_status(:unauthorized)
    end

    it "does not accept a user JWT in place of the key" do
      user = tenant.users.create!(name: "Admin", email: "a@#{SecureRandom.hex(4)}.com", password: "password123", role: "admin")
      get "/api/devolucoes/v1/tiktok/returns", headers: { "Authorization" => "Bearer #{JsonWebToken.encode(user_id: user.id)}" }
      expect(response).to have_http_status(:unauthorized)
    end

    it "cannot reach the rest of the Pricecom API with the key" do
      get "/api/v1/orders", headers: { "X-Api-Key" => raw_key, "Authorization" => "Bearer #{raw_key}" }
      expect(response).to have_http_status(:unauthorized)
    end

    it "only stores the key's digest" do
      key = key_and_raw.first
      expect(key.token_digest).to eq(OpenSSL::Digest::SHA256.hexdigest(raw_key))
      expect(ApiKey.where(token_digest: raw_key)).to be_empty
    end
  end

  describe "GET /tiktok/returns" do
    it "passes TikTok's returns through with pagination info" do
      stub_returns_search
      get_api("/tiktok/returns")

      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body["returns"].size).to eq(JSON.parse(returns_fixture).dig("data", "return_orders").size)
      expect(body["returns"].first["return_id"]).to eq("4041743519508366900")
      expect(body["next_page_token"]).to eq("eyJvZmZzZXQiOjEwfQ==")
      expect(body["total_count"]).to eq(1866)
      expect(key_and_raw.first.reload.last_used_at).to be_present
    end

    it "maps filters to TikTok's body and query (dates in São Paulo time, *_to day included)" do
      stub = stub_request(:post, %r{/return_refund/202309/returns/search})
        .with(
          query: hash_including("page_size" => "20", "page_token" => "abc", "sort_field" => "update_time",
                                "sort_order" => "ASC", "shop_cipher" => "CIPHER"),
          body: {
            return_status: %w[AWAITING_BUYER_SHIP BUYER_SHIPPED_ITEM],
            return_types: %w[RETURN_AND_REFUND],
            order_ids: %w[585048935026951732],
            create_time_ge: Time.find_zone("America/Sao_Paulo").local(2026, 12, 1).to_i,
            create_time_lt: Time.find_zone("America/Sao_Paulo").local(2026, 12, 21).to_i
          }.to_json
        )
        .to_return(status: 200, body: { code: 0, data: { return_orders: [] } }.to_json)

      get_api("/tiktok/returns", params: {
        status: "awaiting_buyer_ship,BUYER_SHIPPED_ITEM", type: "RETURN_AND_REFUND",
        order_id: "585048935026951732", created_from: "2026-12-01", created_to: "2026-12-20",
        page_size: 20, page_token: "abc", sort_by: "update_time", sort_order: "asc"
      })

      expect(response).to have_http_status(:ok)
      expect(stub).to have_been_requested
      expect(response.parsed_body).to eq("returns" => [], "next_page_token" => nil, "total_count" => nil)
    end

    it "rejects bad parameters with 422 before calling TikTok" do
      get_api("/tiktok/returns", params: { page_size: 5 })
      expect(response).to have_http_status(:unprocessable_entity)

      get_api("/tiktok/returns", params: { created_from: "ontem" })
      expect(response).to have_http_status(:unprocessable_entity)

      get_api("/tiktok/returns", params: { order_id: "12;drop" })
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "answers 503 when TikTok rejects Pricecom's token, without touching the credential" do
      stub_returns_search(body: { code: 105_002, message: "Expired credentials" }.to_json)
      get_api("/tiktok/returns")

      expect(response).to have_http_status(:service_unavailable)
      expect(response.parsed_body.dig("error", "code")).to eq("tiktok_sem_autorizacao")
      expect(credential.reload.status).to eq("active")
    end
  end

  describe "GET /tiktok/returns/:return_id" do
    it "returns the return and its records" do
      stub = stub_request(:post, %r{/return_refund/202309/returns/search})
        .with(body: { return_ids: [ "4041743519508366900" ] }.to_json)
        .to_return(status: 200, body: returns_fixture)
      stub_request(:get, %r{/return_refund/202309/returns/4041743519508366900/records})
        .with(query: hash_including("shop_cipher" => "CIPHER"))
        .to_return(status: 200, body: { code: 0, data: { records: [ { event: "BUYER_APPLY", create_time: 1 } ] } }.to_json)

      get_api("/tiktok/returns/4041743519508366900")

      expect(response).to have_http_status(:ok)
      expect(stub).to have_been_requested
      expect(response.parsed_body.dig("return", "order_id")).to eq("585048935026951732")
      expect(response.parsed_body["records"]).to eq([ { "event" => "BUYER_APPLY", "create_time" => 1 } ])
      expect(response.parsed_body["records_error"]).to be_nil
    end

    it "still returns the return when the records call fails" do
      stub_returns_search
      stub_request(:get, %r{/records}).to_return(status: 200, body: { code: 36_009_003, message: "Internal error" }.to_json)

      get_api("/tiktok/returns/4041743519508366900")

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["records"]).to be_nil
      expect(response.parsed_body["records_error"]).to include("Internal error")
    end

    it "answers 404 when TikTok doesn't know the return" do
      stub_returns_search(body: { code: 0, data: { return_orders: [] } }.to_json)
      get_api("/tiktok/returns/123")
      expect(response).to have_http_status(:not_found)
    end

    it "rejects a non-numeric id" do
      get_api("/tiktok/returns/abc")
      expect(response).to have_http_status(:unprocessable_entity)
    end
  end

  describe "GET /tiktok/cancellations" do
    it "passes TikTok's cancellations through" do
      stub = stub_request(:post, %r{/return_refund/202309/cancellations/search})
        .with(
          query: hash_including("page_size" => "50", "sort_order" => "DESC", "shop_cipher" => "CIPHER"),
          body: { cancel_status: %w[CANCELLATION_REQUEST_COMPLETE], update_time_ge: 1_766_000_000 }.to_json
        )
        .to_return(status: 200, body: {
          code: 0,
          data: { cancellations: [ { order_id: "577087614418520388", cancel_id: "1", cancel_status: "CANCELLATION_REQUEST_COMPLETE" } ],
                  next_page_token: "", total_count: 1 }
        }.to_json)

      get_api("/tiktok/cancellations", params: { status: "CANCELLATION_REQUEST_COMPLETE", updated_from: "1766000000" })

      expect(response).to have_http_status(:ok)
      expect(stub).to have_been_requested
      expect(response.parsed_body["cancellations"].first["order_id"]).to eq("577087614418520388")
      expect(response.parsed_body["next_page_token"]).to be_nil
      expect(response.parsed_body["total_count"]).to eq(1)
    end
  end
end
