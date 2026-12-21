module Integrations
  class TiktokOauthTokenClient
    include AdapterHttp

    BASE_URL = "https://auth.tiktok-shops.com".freeze
    TOKEN_PATH = "/api/v2/token/get".freeze
    GRANT_TYPE = "authorized_code".freeze

    def initialize(app_key:, app_secret:)
      @app_key = app_key
      @app_secret = app_secret
    end

    REFRESH_PATH = "/api/v2/token/refresh".freeze

    def exchange(auth_code:)
      body = get_token(auth_code)
      code = body["code"].to_i
      return body.fetch("data", {}) if code.zero?

      raise ApiError, "TikTok OAuth: #{body['message'].presence || 'falha na troca do código'} (code #{body['code']})"
    end

    # GET /api/v2/token/refresh (grant_type=refresh_token). Returns the same
    # "data" shape as #exchange: access_token, access_token_expire_in (Unix
    # seconds), refresh_token, refresh_token_expire_in, granted_scopes...
    # A rejected refresh_token raises AuthenticationError: the shop has to be
    # reconnected through the Pricecom Hub.
    def refresh(refresh_token:)
      response = connection(BASE_URL).get(
        REFRESH_PATH,
        app_key: app_key,
        app_secret: app_secret,
        refresh_token: refresh_token,
        grant_type: "refresh_token"
      )
      body = handle_response(response)
      return body.fetch("data", {}) if body["code"].to_i.zero?

      message = "TikTok OAuth refresh: #{body['message'].presence || 'falha'} (code #{body['code']})"
      raise AuthenticationError, message if body["message"].to_s.downcase.match?(/refresh.?token|expired|invalid/)

      raise ApiError, message
    end

    private

    attr_reader :app_key, :app_secret

    def get_token(auth_code)
      response = connection(BASE_URL).get(
        TOKEN_PATH,
        app_key: app_key,
        app_secret: app_secret,
        auth_code: auth_code,
        grant_type: GRANT_TYPE
      )

      handle_response(response)
    end
  end
end
