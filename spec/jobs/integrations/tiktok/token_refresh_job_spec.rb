require "rails_helper"

RSpec.describe Integrations::Tiktok::TokenRefreshJob do
  let(:tenant) { Tenant.create!(name: "Loja Teste", slug: "loja-#{SecureRandom.hex(4)}") }
  let(:refresh_url) { %r{\Ahttps://auth\.tiktok-shops\.com/api/v2/token/refresh} }

  def create_credential(extra = {}, status = "active")
    tenant.channel_credentials.create!(
      channel: "tiktok",
      status: status,
      credentials: {
        "app_key" => "key123",
        "app_secret" => "secret123",
        "access_token" => "old-access",
        "refresh_token" => "old-refresh",
        "shop_cipher" => "cipher"
      }.merge(extra)
    )
  end

  def stub_refresh(body)
    stub_request(:get, refresh_url).to_return(status: 200, body: body.to_json, headers: { "Content-Type" => "application/json" })
  end

  it "renews a token that expires within the window and keeps the other fields" do
    credential = create_credential({ "access_token_expire_in" => 1.day.from_now.to_i })
    new_exp = 7.days.from_now.to_i
    stub = stub_refresh(code: 0, message: "success", data: {
      access_token: "new-access", access_token_expire_in: new_exp,
      refresh_token: "new-refresh", refresh_token_expire_in: 4_000_000_000
    })

    described_class.new.perform(credential.id)

    expect(stub.with(query: hash_including("refresh_token" => "old-refresh", "grant_type" => "refresh_token", "app_key" => "key123"))).to have_been_made
    stored = credential.reload.credentials
    expect(stored).to include("access_token" => "new-access", "access_token_expire_in" => new_exp,
                              "refresh_token" => "new-refresh", "shop_cipher" => "cipher")
    expect(stored["token_refreshed_at"]).to be_present
    log = IntegrationSyncLog.where(action: "tiktok_token_refresh").last
    expect(log.status).to eq("success")
    expect(log.metadata.to_s).not_to include("new-access")
  end

  it "skips a token that still lives longer than the window" do
    credential = create_credential({ "access_token_expire_in" => 5.days.from_now.to_i })
    described_class.new.perform(credential.id)

    expect(a_request(:get, refresh_url)).not_to have_been_made
    expect(credential.reload.credentials["access_token"]).to eq("old-access")
  end

  it "renews anyway when forced" do
    credential = create_credential({ "access_token_expire_in" => 5.days.from_now.to_i })
    stub_refresh(code: 0, data: { access_token: "new-access", access_token_expire_in: 7.days.from_now.to_i })

    described_class.new.perform(credential.id, force: true)

    expect(credential.reload.credentials).to include("access_token" => "new-access", "refresh_token" => "old-refresh")
  end

  it "repairs an errored connection whose access_token already expired" do
    credential = create_credential({ "access_token_expire_in" => 1.day.ago.to_i }, "error")
    stub_refresh(code: 0, data: { access_token: "new-access", access_token_expire_in: 7.days.from_now.to_i })

    described_class.new.perform(credential.id)

    expect(credential.reload.status).to eq("active")
  end

  it "marks the connection as error when TikTok rejects the refresh_token" do
    credential = create_credential({ "access_token_expire_in" => 1.hour.from_now.to_i })
    stub_refresh(code: 105_004, message: "Invalid refresh_token", data: {})

    described_class.new.perform(credential.id)

    expect(credential.reload.status).to eq("error")
    expect(credential.credentials["access_token"]).to eq("old-access")
    expect(IntegrationSyncLog.where(action: "tiktok_token_refresh").last.status).to eq("error")
  end

  it "keeps the connection active and re-raises on a transient API error" do
    credential = create_credential({ "access_token_expire_in" => 1.hour.from_now.to_i })
    stub_refresh(code: 36_009_004, message: "Internal error", data: {})

    expect { described_class.new.perform(credential.id) }.to raise_error(Integrations::ApiError)
    expect(credential.reload.status).to eq("active")
  end

  it "does nothing without a refresh_token or app credentials" do
    credential = create_credential({ "refresh_token" => nil })
    described_class.new.perform(credential.id)
    expect(a_request(:get, refresh_url)).not_to have_been_made
  end

  describe Integrations::Tiktok::TokenRefreshSchedulerJob do
    include ActiveJob::TestHelper

    it "enqueues one refresh per TikTok connection with a refresh_token" do
      with_token = create_credential
      tenant.channel_credentials.create!(channel: "tiktok", name: "Outra", status: "active", credentials: { "app_key" => "x", "app_secret" => "y" })

      expect { described_class.new.perform }
        .to have_enqueued_job(Integrations::Tiktok::TokenRefreshJob).with(with_token.id).exactly(:once)
    end
  end
end
