module Api
  module Devolucoes
    module V1
      # Read-only API for the external devoluções system. Authenticated ONLY
      # by a scoped ApiKey in the X-Api-Key header — inherits straight from
      # ActionController::API (not ApplicationController), so no user JWT is
      # involved and a key can't reach any other Pricecom route: those keep
      # requiring a JWT, which an ApiKey is not.
      #
      # TikTok calls reuse the token Pricecom already stores in the tenant's
      # TikTok ChannelCredential. This API never refreshes or writes it.
      class BaseController < ActionController::API
        REQUIRED_SCOPE = "devolucoes:read".freeze

        before_action :authenticate_api_key!

        rescue_from ::Devolucoes::TiktokSearchParams::Invalid do |e|
          render_error(:unprocessable_entity, "parametro_invalido", e.message)
        end
        rescue_from Integrations::AuthenticationError do |e|
          render_error(:service_unavailable, "tiktok_sem_autorizacao",
            "O TikTok recusou o token do Pricecom (#{e.message}). É preciso reconectar o TikTok Shop no Pricecom Hub.")
        end
        rescue_from Integrations::RateLimitError do |e|
          response.set_header("Retry-After", e.retry_after.to_s) if e.respond_to?(:retry_after) && e.retry_after.to_i.positive?
          render_error(:too_many_requests, "tiktok_limite", e.message)
        end
        rescue_from Integrations::ApiError, Faraday::Error do |e|
          render_error(:bad_gateway, "tiktok_erro", e.message)
        end

        private

        attr_reader :api_key

        def authenticate_api_key!
          key = ApiKey.authenticate(request.headers["X-Api-Key"])
          return render_error(:unauthorized, "chave_invalida", "Cabeçalho X-Api-Key ausente, inválido ou revogado") unless key
          return render_error(:forbidden, "sem_escopo", "Esta chave não tem o escopo #{REQUIRED_SCOPE}") unless key.allows?(REQUIRED_SCOPE)

          @api_key = key
          key.touch_last_used!
        end

        def tiktok_credential
          @tiktok_credential ||= begin
            pinned = api_key.channel_credential
            if pinned
              raise Integrations::ApiError, "a credencial #{pinned.id} da chave não é TikTok" unless pinned.channel == "tiktok"

              pinned
            else
              candidates = api_key.tenant.channel_credentials.where(channel: "tiktok").order(:id).limit(2).to_a
              unless candidates.one?
                raise Integrations::ApiError,
                  "o tenant tem #{candidates.size} conexão(ões) TikTok; a chave precisa apontar a credencial"
              end

              candidates.first
            end
          end
        end

        def tiktok_adapter
          @tiktok_adapter ||= Integrations::TiktokAdapter.new(tiktok_credential.credentials)
        end

        def render_error(status, code, message)
          render json: { error: { code: code, message: message } }, status: status
        end
      end
    end
  end
end
