module Api
  module V1
    class TiktokOauthController < ApplicationController
      AUTHORIZE_URL = "https://auth.tiktok-shops.com/oauth/authorize".freeze
      MISSING_CREDENTIALS_MESSAGE = "Cadastre App Key e App Secret antes de autorizar".freeze

      skip_before_action :authenticate_request!, only: :callback
      before_action :require_admin!, only: :create_store

      def authorize_url
        credential = resolve_current_credential
        unless credential
          return render json: { error: credential_resolution_error }, status: :unprocessable_entity
        end

        unless tiktok_credentials_configured?(credential)
          return render json: { error: MISSING_CREDENTIALS_MESSAGE }, status: :unprocessable_entity
        end

        render json: {
          channel_credential_id: credential.id,
          connection_name: credential.display_name,
          authorize_url: tiktok_authorize_url(credential)
        }
      end

      # POST /api/v1/integrations/tiktok/stores { name: "Anasol" }
      # Adds another TikTok store that uses the same TikTok app: copies the app
      # key/secret from the original connection (never returned) and answers
      # with the authorize_url. Safe to repeat while the store is not active.
      def create_store
        name = params[:name].to_s.strip
        return render json: { error: "Informe o nome da loja" }, status: :unprocessable_entity if name.blank?

        source = ChannelCredential.primary_for(tenant: current_tenant, channel: "tiktok")
        unless tiktok_credentials_configured?(source)
          return render json: { error: MISSING_CREDENTIALS_MESSAGE }, status: :unprocessable_entity
        end

        credential = current_tenant.channel_credentials.find_or_initialize_by(channel: "tiktok", name: name)
        if credential.new_record?
          credential.status = "pending"
          credential.credentials = {
            "app_key" => tiktok_app_key(source),
            "app_secret" => tiktok_app_secret(source)
          }
          credential.save!
        end

        render json: {
          channel_credential_id: credential.id,
          connection_name: credential.display_name,
          status: credential.status,
          authorize_url: tiktok_authorize_url(credential)
        }
      rescue ActiveRecord::RecordInvalid => e
        render json: { error: e.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
      end

      def callback
        auth_code = params[:code].to_s.strip
        return redirect_error("Callback sem código de autorização") if auth_code.blank?

        state = verified_state
        tenant = resolve_tenant(state)
        return redirect_error("Tenant não identificado no callback do TikTok") unless tenant

        credential = resolve_callback_credential(tenant, state)
        return redirect_error(credential_resolution_error) unless credential
        return redirect_error(MISSING_CREDENTIALS_MESSAGE) unless tiktok_credentials_configured?(credential)

        token_data = Integrations::TiktokOauthTokenClient
          .new(app_key: tiktok_app_key(credential), app_secret: tiktok_app_secret(credential))
          .exchange(auth_code: auth_code)
        authorized_shops = Integrations::TiktokAuthorizedShopsClient
          .new(
            app_key: tiktok_app_key(credential),
            app_secret: tiktok_app_secret(credential),
            access_token: token_data["access_token"]
          )
          .fetch
        selected_shop = single_authorized_shop!(authorized_shops)
        ensure_shop_matches_connection!(credential, selected_shop)

        credential = upsert_credential(credential, token_data, selected_shop: selected_shop, authorized_shops: authorized_shops)
        Channel.ensure_for!(tenant, "tiktok")

        redirect_to frontend_redirect_url(
          "connected",
          "TikTok Shop conectado",
          credential_id: credential.id,
          connection_name: credential.display_name
        ), allow_other_host: true
      rescue Integrations::AuthenticationError, Integrations::ApiError, Integrations::RateLimitError => e
        redirect_error(e.message)
      rescue ActiveRecord::RecordInvalid => e
        redirect_error(e.record.errors.full_messages.to_sentence)
      end

      private

      def resolve_current_credential
        scope = current_tenant.channel_credentials.where(channel: "tiktok")

        if params[:channel_credential_id].present?
          credential = scope.find_by(id: params[:channel_credential_id])
          @credential_resolution_error = "Conexão TikTok não encontrada" unless credential
          return credential
        end

        if params[:name].present?
          credential = scope.find_by(name: params[:name].to_s.strip)
          @credential_resolution_error = "Conexão TikTok '#{params[:name]}' não encontrada" unless credential
          return credential
        end

        # With several stores, the Hub's single "Reconectar" button means the
        # original one; ensure_shop_matches_connection! refuses the callback if
        # the Seller Center is logged in to another store.
        credential = scope.order(:id).first
        @credential_resolution_error = "TikTok ainda não está conectado" unless credential
        credential
      end

      def resolve_callback_credential(tenant, state)
        credential_id = state[:channel_credential_id] || state["channel_credential_id"]
        if credential_id.present?
          credential = tenant.channel_credentials.find_by(id: credential_id, channel: "tiktok")
          @credential_resolution_error = "Conexão TikTok do OAuth não encontrada" unless credential
          return credential
        end

        # Compatibility with an authorize URL generated before multi-store.
        records = tenant.channel_credentials.where(channel: "tiktok").order(:id).limit(2).to_a
        return records.first if records.one?

        @credential_resolution_error = "Não foi possível identificar qual conexão TikTok deve receber a autorização"
        nil
      end

      def credential_resolution_error
        @credential_resolution_error.presence || "Conexão TikTok não identificada"
      end

      def tiktok_authorize_url(credential)
        uri = URI.parse(AUTHORIZE_URL)
        uri.query = {
          app_key: tiktok_app_key(credential),
          state: oauth_state(credential),
          redirect_uri: tiktok_callback_url
        }.to_query
        uri.to_s
      end

      def oauth_state(credential)
        Rails.application.message_verifier(:tiktok_oauth_state)
          .generate(
            { tenant_id: current_tenant.id, channel_credential_id: credential.id },
            expires_in: 10.minutes
          )
      end

      def tiktok_callback_url
        "#{request.base_url.sub(/\Ahttp:/, "https:")}/api/v1/webhooks/tiktok"
      end

      def tiktok_credentials_configured?(credential)
        tiktok_app_key(credential).present? && tiktok_app_secret(credential).present?
      end

      def tiktok_app_key(credential)
        tiktok_credential_value(credential, "app_key")
      end

      def tiktok_app_secret(credential)
        tiktok_credential_value(credential, "app_secret")
      end

      def tiktok_credential_value(credential, key)
        credentials = (credential&.credentials || {}).to_h
        credentials[key].presence || credentials[key.to_sym].presence
      end

      def resolve_tenant(state)
        tenant_id = state[:tenant_id] || state["tenant_id"]
        return Tenant.find_by(id: tenant_id) if tenant_id.present?

        slug = state[:tenant_slug] || state["tenant_slug"] || params[:tenant_slug].presence
        slug.present? ? Tenant.find_by(slug: slug) : nil
      end

      def verified_state
        return {} if params[:state].blank?

        Rails.application.message_verifier(:tiktok_oauth_state).verify(params[:state])
      rescue ActiveSupport::MessageVerifier::InvalidSignature, TypeError
        {}
      end

      def upsert_credential(credential, token_data, selected_shop:, authorized_shops:)
        selected_shop = normalize_authorized_shop(selected_shop)

        credential.status = "active"
        credential.credentials = credential.credentials.to_h.merge(
          "access_token" => token_data["access_token"],
          "refresh_token" => token_data["refresh_token"],
          "access_token_expire_in" => token_data["access_token_expire_in"],
          "refresh_token_expire_in" => token_data["refresh_token_expire_in"],
          "open_id" => token_data["open_id"],
          "seller_name" => token_data["seller_name"],
          "seller_base_region" => token_data["seller_base_region"],
          "user_type" => token_data["user_type"],
          "granted_scopes" => token_data["granted_scopes"],
          "shop_cipher" => selected_shop["cipher"],
          "shop_id" => selected_shop["id"],
          "shop_name" => selected_shop["name"],
          "shop_code" => selected_shop["code"],
          "shop_seller_type" => selected_shop["seller_type"],
          "authorized_shops" => authorized_shops.map { |shop| normalize_authorized_shop(shop) },
          "shop_region" => selected_shop["region"] || params[:shop_region],
          "locale" => params[:locale],
          "oauth_connected_at" => Time.current.iso8601
        ).compact
        credential.save!
        credential
      end

      def single_authorized_shop!(shops)
        normalized_shops = Array(shops).map { |shop| normalize_authorized_shop(shop) }
        raise Integrations::ApiError, "TikTok OAuth: nenhuma loja autorizada retornada" if normalized_shops.empty?

        if normalized_shops.many?
          raise Integrations::ApiError,
            "TikTok OAuth: múltiplas lojas retornadas; autorize apenas uma loja por conexão do Pricecom"
        end

        shop = normalized_shops.first
        return shop if shop["cipher"].present?

        raise Integrations::ApiError, "TikTok OAuth: shop_cipher não retornado pela API de lojas autorizadas"
      end

      # The authorization belongs to whichever store the Seller Center is
      # logged in to. Without this check, reconnecting store A while logged in
      # to store B would silently replace A's token with B's.
      def ensure_shop_matches_connection!(credential, shop)
        shop_id = shop["id"].to_s
        return if shop_id.blank?

        current_id = credential.credentials.to_h["shop_id"].to_s
        if current_id.present? && current_id != shop_id
          raise Integrations::ApiError,
            "TikTok OAuth: o Seller Center está na loja '#{shop["name"]}', mas a conexão '#{credential.display_name}' é de outra loja"
        end

        other = ChannelCredential.where(channel: "tiktok").where.not(id: credential.id).find do |candidate|
          candidate.credentials.to_h["shop_id"].to_s == shop_id
        end
        return unless other

        raise Integrations::ApiError, "TikTok OAuth: a loja '#{shop["name"]}' já está ligada em outra conexão do Pricecom"
      end

      def normalize_authorized_shop(shop)
        values = shop.to_h.with_indifferent_access
        {
          "id" => values[:id],
          "name" => values[:name],
          "region" => values[:region],
          "seller_type" => values[:seller_type],
          "cipher" => values[:cipher],
          "code" => values[:code]
        }.compact
      end

      def redirect_error(message)
        redirect_to frontend_redirect_url("error", message), allow_other_host: true
      end

      def frontend_redirect_url(status, message, extra = {})
        uri = URI.parse("#{frontend_base_url}/integracoes")
        uri.query = {
          tiktok: status,
          message: message
        }.merge(extra).to_query
        uri.to_s
      end

      def frontend_base_url
        ENV.fetch("FRONTEND_URL", "https://pricecom-pricecom-web.dzxtro.easypanel.host").delete_suffix("/")
      end
    end
  end
end
