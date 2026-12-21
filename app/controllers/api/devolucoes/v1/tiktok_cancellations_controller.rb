module Api
  module Devolucoes
    module V1
      # GET /api/devolucoes/v1/tiktok/cancellations
      #
      # Pass-through of TikTok's Search Cancellations 202309 entries
      # (data.cancellations[]).
      class TiktokCancellationsController < BaseController
        def index
          search = ::Devolucoes::TiktokSearchParams.for_cancellations(params)
          data = tiktok_adapter.fetch_cancellations(
            filters: search[:filters],
            page_token: search[:page_token],
            page_size: search[:page_size],
            sort_field: search[:sort_field],
            sort_order: search[:sort_order]
          )

          render json: {
            cancellations: Array(data["cancellations"]),
            next_page_token: data["next_page_token"].presence,
            total_count: data["total_count"]
          }
        end
      end
    end
  end
end
