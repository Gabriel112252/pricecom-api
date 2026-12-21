module Api
  module Devolucoes
    module V1
      # GET /api/devolucoes/v1/tiktok/returns
      # GET /api/devolucoes/v1/tiktok/returns/:return_id
      #
      # Straight pass-through of TikTok's Search Returns 202309 entries
      # (data.return_orders[]) — no renaming, so TikTok's own reference
      # documents every field.
      class TiktokReturnsController < BaseController
        def index
          search = ::Devolucoes::TiktokSearchParams.for_returns(params)
          data = tiktok_adapter.fetch_returns(
            filters: search[:filters],
            page_token: search[:page_token],
            page_size: search[:page_size],
            sort_field: search[:sort_field],
            sort_order: search[:sort_order]
          )

          render json: {
            returns: Array(data["return_orders"]),
            next_page_token: data["next_page_token"].presence,
            total_count: data["total_count"]
          }
        end

        def show
          return_id = params[:return_id].to_s
          unless return_id.match?(::Devolucoes::TiktokSearchParams::ID_FORMAT)
            return render_error(:unprocessable_entity, "parametro_invalido", "return_id deve ser numérico")
          end

          data = tiktok_adapter.fetch_returns(filters: { return_ids: [ return_id ] }, page_size: 10)
          found = Array(data["return_orders"]).find { |r| r["return_id"].to_s == return_id }
          return render_error(:not_found, "nao_encontrada", "Devolução #{return_id} não encontrada no TikTok") unless found

          records, records_error = fetch_records(return_id)
          render json: { return: found, records: records, records_error: records_error }
        end

        private

        # The timeline is a nice-to-have: a failure there must not hide the
        # return itself. Auth/rate-limit errors still bubble up (same cause
        # would have failed the search above anyway).
        def fetch_records(return_id)
          [ Array(tiktok_adapter.fetch_return_records(return_id)["records"]), nil ]
        rescue Integrations::ApiError, Faraday::Error => e
          [ nil, e.message ]
        end
      end
    end
  end
end
