module Integrations
  # TikTok Shop Partner API (Product + Order modules).
  #
  # Verified against TikTok Shop Partner Center docs in July 2026:
  # - Auth/signature: API version 202309+ sends access tokens through
  #   `x-tts-access-token`, signs only query params excluding
  #   `sign`/`access_token`, and appends the JSON body for non-multipart
  #   requests.
  # - Product payload: Search Products 202309
  #   (partner.tiktokshop.com/docv2/page/search-products-202309) — each
  #   skus[] entry has `id`, `seller_sku`, `price.{currency,
  #   tax_exclusive_price, sale_price}` and `inventory[].{warehouse_id,
  #   quantity}`. There is no `sku_id` or `price.amount` field. Each
  #   product (the sku's parent) also has its own `id` — the product_id
  #   #update_stock's write endpoint needs, see #fetch_products.
  # - Order payload: Get Order List 202309
  #   (partner.tiktokshop.com/docv2/page/get-order-list-202309) —
  #   pagination/sort go in the query string, time/status filters in the
  #   JSON body, shop_cipher required in the query.
  # - Write path (added 2026-07-21, confirmed from Partner Center, not
  #   inferred): Update Inventory 202309 (POST /product/202309/products/
  #   {product_id}/inventory/update) and Get Warehouse List 202309
  #   (GET /logistics/202309/warehouses) — see #update_stock/
  #   #resolve_warehouse_id.
  # - Return/refund path: Search Returns 202309 (POST /return_refund/202309/
  #   returns/search). Shape CONFIRMED via a real production call (tenant
  #   Hidrabene, 2026-07-28) — see #fetch_returns and
  #   spec/fixtures/integrations/tiktok_returns.json for the verbatim
  #   response. An earlier version of this adapter guessed the shape from
  #   the open-source SDK github.com/hsib19/tiktok-shop-sdk before this was
  #   confirmed; that guess is gone now that real data exists — see
  #   TiktokReturnRefundNormalizer for what's still unconfirmed
  #   (return_status terminal values).
  # - Analytics path: Get Shop Performance 202405 (GET /analytics/202405/
  #   shop/performance). Call CONFIRMED working in production (2026-07-28)
  #   — including gmv_breakdowns[].type's new content-type taxonomy
  #   (LIVE/VIDEO/PRODUCT_CARD, not the legacy Organic/Ads split) — see
  #   #fetch_shop_analytics and Integrations::Tiktok::ShopAnalyticsSyncService.
  #   The rest of the response shape is still the open-source SDK's guess,
  #   not independently re-verified — see #fetch_shop_analytics for exactly
  #   which fields are and aren't. ShopAnalyticsSyncSchedulerJob is written
  #   but deliberately NOT wired into config/schedule.yml yet (commented
  #   out) — run it manually via console first.
  class TiktokAdapter < BaseChannelAdapter
    include TiktokRequestSigning

    BASE_URL = "https://open-api.tiktokglobalshop.com".freeze
    PRODUCT_SEARCH_PATH = "/product/202309/products/search".freeze
    PRODUCT_ACTIVATE_PATH = "/product/202309/products/activate".freeze
    PRODUCT_DEACTIVATE_PATH = "/product/202309/products/deactivate".freeze
    INVENTORY_SEARCH_PATH = "/product/202309/inventory/search".freeze
    WAREHOUSE_LIST_PATH = "/logistics/202309/warehouses".freeze
    ORDER_SEARCH_PATH = "/order/202309/orders/search".freeze
    ORDER_DETAIL_PATH = "/order/202309/orders".freeze
    FINANCIAL_STATEMENTS_PATH = "/finance/202309/statements".freeze
    STATEMENT_TRANSACTIONS_PATH = "/finance/202501/statements".freeze
    ORDER_STATEMENT_TRANSACTIONS_PATH = "/finance/202501/orders".freeze
    RETURN_SEARCH_PATH = "/return_refund/202309/returns/search".freeze
    # Search Cancellations 202309 (scope seller.return_refund.basic) — body
    # filters cancel_ids/order_ids/buyer_user_ids/cancel_types/cancel_status/
    # create_time_ge.../update_time_ge..., page_size 1-50 in the query; the
    # response array is data.cancellations. Taken from the Partner Center API
    # reference (2026-12-21).
    CANCELLATION_SEARCH_PATH = "/return_refund/202309/cancellations/search".freeze
    # Get Return Records 202309 — GET, the return's timeline. Dynamic
    # {return_id} segment, so matched by pattern in #shop_scoped_query_params.
    RETURN_RECORDS_PATH_PATTERN = %r{\A/return_refund/202309/returns/\d+/records\z}.freeze
    SHOP_PERFORMANCE_PATH = "/analytics/202405/shop/performance".freeze
    # Shop videos (Analytics module, scope data.shop_analytics.public.read —
    # "TikTok Shop Analytics", the same package Get Shop Performance uses).
    # Shapes taken from the Partner Center API reference on 2026-11-25
    # (get-shop-video-performance-list-202605 and
    # get-shop-videos-performance-details-202609), NOT yet confirmed against
    # a real Hidrabene call — see #fetch_shop_videos/#fetch_shop_video_details.
    # Both are GETs with every filter in the query string. The reference says
    # a range may span 60 days, but production (Hidrabene, 2026-11-25) rejects
    # anything over 30 with code 28001022 "date range cannot exceed 30 days" —
    # 30 it is, for both.
    SHOP_VIDEOS_PERFORMANCE_PATH = "/analytics/202605/shop_videos/performance".freeze
    SHOP_VIDEOS_BATCH_PERFORMANCE_PATH = "/analytics/202609/shop_videos/batch_performance".freeze
    SHOP_VIDEOS_MAX_RANGE_DAYS = 30
    SHOP_VIDEOS_PAGE_SIZE = 100
    # Affiliate Seller API — paths and schemas CONFIRMED via the Partner
    # Center API Testing Tool against the real Hidrabene credential
    # (2026-08-04), not inferred. Version 202508 was the newest observed
    # (202412 also responded); if 202508 turns out unstable, this is the
    # single place to roll back.
    # - Get Message in the Conversation: CONFIRMED in production (Hidrabene,
    #   2026-08-06) — GET /affiliate_seller/202412/conversation/{id}/messages
    #   (singular "conversation", not to be confused with the plural
    #   AFFILIATE_CONVERSATIONS_PATH above), scope
    #   seller.affiliate_messages.write, page_size max 20. content comes back
    #   as a nested JSON string (same {"content": "..."} shape as
    #   #send_message's request body); there is no sender.role/nickname, only
    #   sender_id — see #fetch_conversation_messages and
    #   Integrations::Tiktok::AffiliateConversationSyncService for how the
    #   caller infers inbound/outbound from it.
    # - Get Latest Unread Messages: like #send_message, this one is 202508
    #   in the "newest observed" sense above but actually LIVES on 202412 —
    #   confirmed in production (Hidrabene, 2026-08-06):
    #   adapter.send(:get, "/affiliate_seller/202412/conversations/messages/
    #   list/newest", ...) => {"code"=>0, "data"=>{"newest_message_list"=>[]}}
    #   while 202508 fails with code 36009004 "Invalid API version". This
    #   was broken SILENTLY since the endpoint first shipped — every
    #   "Ainda não visualizou" card in campaigns and the "unread first"
    #   sort in Meus Afiliados degraded through their generic rescue
    #   (AuthenticationError/RateLimitError/ApiError) and always reported
    #   "não foi possível verificar" / no unread, never a visible error.
    AFFILIATE_TARGET_COLLABORATIONS_SEARCH_PATH = "/affiliate_seller/202508/target_collaborations/search".freeze
    AFFILIATE_CONVERSATIONS_PATH = "/affiliate_seller/202508/conversations".freeze
    AFFILIATE_UNREAD_MESSAGES_PATH = "/affiliate_seller/202412/conversations/messages/list/newest".freeze
    # Search Target Collaborations requires collaboration_status in the
    # body — confirmed in production (2026-08-04): omitting it fails with
    # code 36009004 "CollaborationStatus is a required field and has not
    # been provided." Only "ONGOING" is confirmed to work (the value used
    # manually in the Partner Center Testing Tool example that was tested
    # before this bug shipped). TikTok's status enum almost certainly has
    # more values (e.g. an accepted-but-not-started or an ended
    # collaboration), but the exact names are NOT confirmed — do not guess
    # and add them here, same discipline as
    # TiktokReturnRefundNormalizer's return_status. AffiliateSyncService
    # loops this list, one full paginated pass per status; extend it only
    # after checking the Testing Tool's field doc for the real enum.
    AFFILIATE_COLLABORATION_STATUSES = %w[ONGOING].freeze
    SHOP_SCOPED_PATHS = [
      PRODUCT_SEARCH_PATH,
      PRODUCT_ACTIVATE_PATH,
      PRODUCT_DEACTIVATE_PATH,
      INVENTORY_SEARCH_PATH,
      WAREHOUSE_LIST_PATH,
      ORDER_SEARCH_PATH,
      ORDER_DETAIL_PATH,
      FINANCIAL_STATEMENTS_PATH,
      RETURN_SEARCH_PATH,
      CANCELLATION_SEARCH_PATH,
      SHOP_PERFORMANCE_PATH,
      SHOP_VIDEOS_PERFORMANCE_PATH,
      SHOP_VIDEOS_BATCH_PERFORMANCE_PATH,
      AFFILIATE_TARGET_COLLABORATIONS_SEARCH_PATH,
      AFFILIATE_CONVERSATIONS_PATH,
      AFFILIATE_UNREAD_MESSAGES_PATH
    ].freeze
    # Dynamic-segment affiliate paths (/target_collaborations/{id},
    # /conversations/{id}/messages) can't live in the exact-match
    # SHOP_SCOPED_PATHS list — matched by pattern, same technique already
    # used for the inventory-update path below.
    AFFILIATE_TARGET_COLLABORATION_DETAIL_PATH_PATTERN = %r{\A/affiliate_seller/202508/target_collaborations/[^/]+\z}.freeze
    # Send Message lives on API version 202412, NOT 202508 like the rest of
    # the Affiliate Seller endpoints above — confirmed by manual testing
    # against production (2026-08-05): sending version=202412 as a query
    # param (mirroring the #affiliate_path? fix for the other endpoints)
    # still failed with code 36009004 "Invalid API version". The version
    # has to be the one baked into the path itself, and nothing extra
    # added to the query string — see #send_message.
    AFFILIATE_CONVERSATION_MESSAGES_PATH_PATTERN = %r{\A/affiliate_seller/202412/conversations/[^/]+/messages\z}.freeze
    # Get Message in the Conversation — also 202412, but singular
    # "conversation" (not "conversations" like #send_message's path above).
    # Distinct pattern, distinct constant — do not merge the two, the path
    # shapes really differ. See #fetch_conversation_messages.
    AFFILIATE_CONVERSATION_GET_MESSAGES_PATH_PATTERN = %r{\A/affiliate_seller/202412/conversation/[^/]+/messages\z}.freeze
    # The inventory-update path has a dynamic {product_id} segment, so it
    # can't live in SHOP_SCOPED_PATHS (an exact-match list) — matched by
    # pattern instead, see #shop_scoped_query_params.
    INVENTORY_UPDATE_PATH_PATTERN = %r{\A/product/202309/products/[^/]+/inventory/update\z}.freeze
    ORDER_DETAIL_MAX_IDS = 50
    PAGE_SIZE = 100
    ORDERS_PAGE_SIZE = 50

    # code => 0 means success. Auth/permission failures show up as the
    # 105xxx code family (e.g. 105005 already observed in production when
    # the app lacks the scope for an endpoint); keyword matching stays as a
    # fallback for other auth-shaped messages.
    AUTH_ERROR_KEYWORDS = %w[sign signature access_token token auth].freeze
    PERMISSION_ERROR_KEYWORDS = %w[permission scope].freeze + [ "not authorized", "unauthorized" ].freeze
    AUTH_ERROR_CODES = (105_000..105_999).freeze
    RATE_LIMIT_KEYWORDS = %w[rate frequency too many limit].freeze

    def authenticate
      post(PRODUCT_SEARCH_PATH, {}, query_params: { page_size: 1 })
      true
    end

    def fetch_products
      skus = []
      page_token = nil

      loop do
        query_params = { page_size: PAGE_SIZE, page_token: page_token }.compact
        body = post(PRODUCT_SEARCH_PATH, {}, query_params: query_params)
        data = body["data"] || {}

        (data["products"] || []).each do |product|
          (product["skus"] || []).each do |sku|
            skus << sku.merge(
              "_product_title" => product["title"] || product["product_name"],
              # Parent product id (distinct from the sku's own "id") — needed
              # by the inventory-update endpoint's {product_id} path param.
              # Free on this same call, like Shopify's inventory_item_id —
              # see #normalize_product/external_product_id.
              "_parent_product_id" => product["id"],
              # Product-level selling status (DRAFT/PENDING/FAILED/ACTIVATE/
              # SELLER_DEACTIVATED/PLATFORM_DEACTIVATED/FREEZE/DELETED) —
              # also free on this call, see #normalize_selling_status.
              "_product_status" => product["status"]
            )
          end
        end

        page_token = data["next_page_token"]
        break if page_token.blank?
      end

      skus
    end

    def fetch_stock(external_id)
      body = post(INVENTORY_SEARCH_PATH, { sku_ids: [ external_id.to_s ] })
      inventories = body.dig("data", "inventory") || []
      inventories.sum do |inventory|
        (inventory["skus"] || []).sum { |sku| sku["total_available_quantity"].to_i }
      end
    end

    # Get Warehouse List 202309 (confirmed straight from Partner Center,
    # 2026-07-21 — not inferred): GET /logistics/202309/warehouses, no
    # extra query params beyond the usual app_key/timestamp/sign/
    # shop_cipher. Returns every warehouse on the seller's account
    # (sales, and potentially other kinds — see #resolve_warehouse_id for
    # why sales_warehouse-only is a documented assumption, not confirmed
    # from a real multi-warehouse Hidrabene payload).
    # → [{ id:, name:, effect_status:, type:, is_default: }, ...]
    def fetch_warehouses
      body = get(WAREHOUSE_LIST_PATH)
      (body.dig("data", "warehouses") || []).map { |raw| normalize_warehouse(raw) }
    end

    # Writes stock via POST /product/202309/products/{product_id}/
    # inventory/update — confirmed straight from Partner Center,
    # 2026-07-21, body `{ skus: [{ id:, inventory: [{ warehouse_id:,
    # quantity: }] }] }`.
    #
    # `product_id:` is required here rather than resolved internally —
    # same reason as ShopifyAdapter#update_stock's `inventory_item_id:`:
    # this adapter has no ActiveRecord access, so the caller resolves it
    # from the already-persisted ChannelProductListing#external_product_id
    # (see TiktokAdapter's class comment / #fetch_products) instead of this
    # method reaching into the database itself.
    #
    # backorder_quantity/handling_time are deliberately NOT sent — see the
    # 2026-07-21 investigation: every source found (TikTok's own docs on
    # the opt-in "Backorder" feature, and the laraditz/tiktok community
    # SDK's own working usage example) treats them as optional extras tied
    # to a seller-configured feature, not required for a plain stock
    # write. If that turns out to be wrong, TikTok's own code!=0 response
    # surfaces as a clean ApiError via #raise_on_body_error — not a silent
    # wrong write.
    def update_stock(external_id:, quantity:, product_id:)
      if product_id.blank?
        raise ArgumentError, "TiktokAdapter#update_stock: product_id ausente para sku=#{external_id}"
      end

      path = "/product/202309/products/#{product_id}/inventory/update"
      body = {
        skus: [
          { id: external_id.to_s, inventory: [ { warehouse_id: resolve_warehouse_id, quantity: quantity.to_i } ] }
        ]
      }
      post(path, body)
    end

    # `seller_sku` is optional in TikTok Shop (sellers often leave it
    # blank, and the API then returns an empty string), so fall back to the
    # TikTok-generated SKU `id` — otherwise every SKU without a seller code
    # is dropped by ProductSyncService as "sem SKU externo".
    # `sale_price` (tax-inclusive) only exists for CN cross-border sellers;
    # `tax_exclusive_price` is the regular selling-price field.
    def normalize_product(raw)
      {
        external_id:         raw["id"].to_s,
        external_sku:        raw["seller_sku"].presence || raw["id"].to_s,
        name:                raw["_product_title"],
        price:               to_decimal(raw.dig("price", "sale_price").presence || raw.dig("price", "tax_exclusive_price")),
        stock_qty:           to_decimal((raw["inventory"] || []).sum { |inv| inv["quantity"].to_i }),
        external_product_id: raw["_parent_product_id"]&.to_s,
        raw:                 raw.except("_product_title", "_parent_product_id", "_product_status")
      }.merge(normalize_selling_status(raw))
    end

    # ACTIVATE is the only status TikTok Shop actually sells through — every
    # other value in Search Products 202309's documented status list is
    # either pre-listing (DRAFT/PENDING/FAILED) or a platform/seller-side
    # takedown (SELLER_DEACTIVATED/PLATFORM_DEACTIVATED/FREEZE/DELETED).
    # None of those are ever offered as an editable target in the UI (see
    # the Fase 4 modal) — TikTok only exposes an activate/deactivate toggle,
    # never direct control over the platform-controlled ones.
    def normalize_selling_status(raw)
      status = raw["_product_status"]

      selling_status =
        case status
        when "ACTIVATE" then "selling"
        when "DRAFT", "PENDING", "FAILED" then "reviewing"
        when "SELLER_DEACTIVATED" then "inactive"
        when "PLATFORM_DEACTIVATED", "FREEZE" then "platform_blocked"
        when "DELETED" then "deleted"
        else "unknown"
        end

      {
        remote_status: status,
        remote_status_reason: nil,
        remote_status_metadata: {},
        selling_status: selling_status,
        selling_enabled: status == "ACTIVATE",
        replenishment_eligible: status == "ACTIVATE"
      }
    end

    # Fase 4 modal actions — activate/deactivate only (see
    # #normalize_selling_status's comment on why the platform-controlled
    # statuses are never offered as an editable target). Per TikTok Shop
    # Partner Center's Product module: POST /product/202309/products/
    # activate and .../deactivate, body { product_ids: [...] } — not
    # verified against a live store, same disclosure as the rest of this
    # adapter's write path (#update_stock).
    def activate_product(product_id:)
      post(PRODUCT_ACTIVATE_PATH, { product_ids: [ product_id.to_s ] })
    end

    def deactivate_product(product_id:)
      post(PRODUCT_DEACTIVATE_PATH, { product_ids: [ product_id.to_s ] })
    end

    # One page of the Get Order List API. Time/status filters
    # (create_time_ge/lt, update_time_ge/lt, order_status) belong in the
    # JSON body; page_size/page_token/sort_* belong in the query string.
    # Returns the response's "data" hash: { "orders" => [...],
    # "next_page_token" => ..., "total_count" => ... }.
    def fetch_orders_page(filters: {}, page_token: nil, page_size: ORDERS_PAGE_SIZE, sort_field: "create_time")
      query_params = {
        page_size:  page_size,
        page_token: page_token.presence,
        sort_field: sort_field,
        sort_order: "ASC"
      }.compact

      body = post(ORDER_SEARCH_PATH, filters.compact, query_params: query_params)
      body["data"] || {}
    end

    # Get Order Detail 202309
    # (partner.tiktokshop.com/docv2/page/get-order-detail-202309): GET with
    # the order ids as a comma-separated `ids` query param, up to 50 per
    # call. Returns the "orders" array (same order shape as Get Order List,
    # plus detail-only fields).
    def fetch_order_details(order_ids)
      ids = Array(order_ids).map(&:to_s).reject(&:blank?)
      return [] if ids.empty?
      if ids.size > ORDER_DETAIL_MAX_IDS
        raise ArgumentError, "TiktokAdapter#fetch_order_details aceita no máximo #{ORDER_DETAIL_MAX_IDS} ids por chamada"
      end

      body = get(ORDER_DETAIL_PATH, query_params: { ids: ids.join(",") })
      body.dig("data", "orders") || []
    end

    # Search Returns 202309 (return_refund/202309/returns/search) — same
    # body/query split as Get Order List: return_ids/order_ids/
    # buyer_user_ids/return_types/return_status/create_time_ge.../
    # update_time_ge... filters go in the JSON body, page_size/page_token/
    # sort_* in the query string. Returns the response's "data" hash:
    # { "return_orders" => [...], "next_page_token" => ..., "total_count" => ... }.
    #
    # Shape CONFIRMED via a real production call (tenant Hidrabene,
    # 2026-07-28) — see spec/fixtures/integrations/tiktok_returns.json for
    # the verbatim response: return_orders[] entries carry order_id/
    # return_id/return_type/return_status/return_reason(_text)/create_time/
    # update_time/refund_amount{currency,refund_total,refund_subtotal,
    # refund_shipping_fee,refund_tax}. There is NO `partial_refund` field —
    # an earlier version of this method assumed one existed, guessed from
    # the open-source SDK github.com/hsib19/tiktok-shop-sdk; that guess
    # didn't hold up against the real payload and is gone. return_status
    # terminal values (approved/rejected/completed/cancelled) are still
    # unconfirmed — see TiktokReturnRefundNormalizer.
    def fetch_returns(filters: {}, page_token: nil, page_size: PAGE_SIZE, sort_field: "create_time", sort_order: "ASC")
      query_params = {
        page_size:  page_size,
        page_token: page_token.presence,
        sort_field: sort_field,
        sort_order: sort_order
      }.compact

      body = post(RETURN_SEARCH_PATH, filters.compact, query_params: query_params)
      body["data"] || {}
    end

    # Search Cancellations 202309 — same body/query split as #fetch_returns.
    # Returns the response's "data" hash: { "cancellations" => [...],
    # "next_page_token" => ..., "total_count" => ... }.
    def fetch_cancellations(filters: {}, page_token: nil, page_size: 50, sort_field: "create_time", sort_order: "ASC")
      query_params = {
        page_size:  page_size,
        page_token: page_token.presence,
        sort_field: sort_field,
        sort_order: sort_order
      }.compact

      body = post(CANCELLATION_SEARCH_PATH, filters.compact, query_params: query_params)
      body["data"] || {}
    end

    # Get Return Records 202309 — the timeline of one return. Returns the
    # response's "data" hash ({ "records" => [...] }).
    def fetch_return_records(return_id)
      id = return_id.to_s
      raise ArgumentError, "TiktokAdapter#fetch_return_records: return_id inválido" unless id.match?(/\A\d+\z/)

      body = get("/return_refund/202309/returns/#{id}/records")
      body["data"] || {}
    end

    # Get Shop Performance 202405 (analytics/202405/shop/performance) — the
    # API behind Seller Center > Analytics > Growth & Insights > Sales
    # Performance > Gross Revenue card > "Breakdown". GET, all params in
    # the query string (no body), same as #fetch_order_statement_transactions.
    #
    # CONFIRMED working against production (2026-07-28, tenant Hidrabene):
    # the call succeeds, and gmv_breakdowns[].type returns the NEW
    # content-type taxonomy — LIVE, VIDEO, PRODUCT_CARD — not the legacy
    # Organic/Ads + Affiliate/Non-affiliate split (see
    # ShopAnalyticsSyncService, which maps these three into
    # ShopAnalyticsSnapshot#gmv_live/gmv_video/gmv_product_card). The rest
    # of the field list below is still only the open-source SDK's guess
    # (github.com/hsib19/tiktok-shop-sdk, packages/sdk/src/types/
    # AnalyticsType.ts) — gmv/orders/buyers/product_impressions/
    # product_page_views/refunds/cancellations_and_returns (what
    # ShopAnalyticsSyncService reads) have NOT each been individually
    # eyeballed against the raw response the way gmv_breakdowns.type was;
    # double check the persisted ShopAnalyticsSnapshot's raw_response
    # column against this list after the first manual run.
    #
    # The analytics scope itself did need separate approval in the Partner
    # Center beyond what was already granted for Order/Finance/Return —
    # best-guess scope key "seller.analytics.basic" (by analogy with
    # "seller.order.info" / "seller.finance.info" /
    # "seller.return_refund.basic") was never independently verified as
    # the literal string, since the call above already succeeds.
    #
    # Expected response (body["data"]["performance"] — an array, one entry
    # per requested interval): each entry has intervals: [{ start_date,
    # end_date, gmv: {amount, currency}, gmv_breakdowns: [{amount,
    # currency, type}], sku_orders, orders, avg_order_value: {amount,
    # currency}, units_sold, buyers, buyer_breakdowns: [{amount, type}],
    # product_impressions, product_impression_breakdowns: [...],
    # product_page_views, product_page_view_breakdowns: [...],
    # avg_product_page_visitors, avg_product_page_visitor_breakdowns: [...],
    # refunds: {amount, currency}, cancellations_and_returns }], plus
    # comparison_intervals (same shape, only present with with_comparison:
    # true) and a top-level latest_available_date.
    #
    # date_to is treated as INCLUSIVE by callers (same convention as
    # StatementFinancialBackfillService#api_to) — end_date_lt is TikTok's
    # own EXCLUSIVE upper bound, so the next day is sent.
    def fetch_shop_analytics(date_from:, date_to:, with_comparison: false, granularity: "ALL", currency: "LOCAL")
      query_params = {
        start_date_ge:   date_from.to_date.iso8601,
        end_date_lt:     (date_to.to_date + 1.day).iso8601,
        with_comparison: with_comparison,
        granularity:     granularity,
        currency:        currency
      }.compact

      body = get(SHOP_PERFORMANCE_PATH, query_params: query_params)
      body["data"] || {}
    end

    # Get Shop Video Performance List 202605 — one page of the videos that
    # promoted this shop's products in [date_from, date_to] (both
    # INCLUSIVE here; end_date_lt is sent as the next day, same convention
    # as #fetch_shop_analytics). account_type narrows by who posted:
    # ALL, OFFICIAL_ACCOUNTS, MARKETING_ACCOUNTS or AFFILIATE_ACCOUNTS.
    # Returns the `data` envelope: videos[] (id, title, username, duration,
    # video_post_time "YYYY-MM-DD HH:MM:SS", creator{open_id, user_name,
    # nick_name, author_type}, products[]{id, name} and the metrics),
    # next_page_token (blank = last page), total_count, latest_available_date.
    def fetch_shop_videos(date_from:, date_to:, account_type: "AFFILIATE_ACCOUNTS", page_token: nil, page_size: SHOP_VIDEOS_PAGE_SIZE)
      query_params = shop_videos_date_range(date_from, date_to).merge(
        account_type: account_type,
        page_size: page_size,
        page_token: page_token.presence,
        currency: "LOCAL"
      ).compact

      body = get(SHOP_VIDEOS_PERFORMANCE_PATH, query_params: query_params)
      body["data"] || {}
    end

    # Get Shop Videos Performance Details 202609 — the only shop-videos
    # endpoint that returns the video file itself: each videos[] entry has
    # video_id, video{id, play_url, thumbnail_url, duration, title, username,
    # video_post_time (unix seconds as a string)} and, for an id TikTok
    # rejects, error{code, message} instead. video_ids is a []int sent the
    # way the reference example does it: `video_ids=[id1,id2]` in the query.
    # The date range only scopes the metrics (performance), not the video
    # metadata. Returns the videos[] array.
    def fetch_shop_video_details(video_ids:, date_from:, date_to:)
      ids = Array(video_ids).map { |id| id.to_s.strip }.reject(&:blank?)
      raise ArgumentError, "TiktokAdapter#fetch_shop_video_details: informe ao menos um video_id" if ids.empty?
      unless ids.all? { |id| id.match?(/\A\d+\z/) }
        raise ArgumentError, "TiktokAdapter#fetch_shop_video_details: video_ids precisam ser numéricos"
      end

      query_params = shop_videos_date_range(date_from, date_to).merge(
        video_ids: "[#{ids.join(',')}]",
        granularity: "ALL",
        currency: "LOCAL"
      )

      body = get(SHOP_VIDEOS_BATCH_PERFORMANCE_PATH, query_params: query_params)
      Array(body.dig("data", "videos"))
    end

    # Finance API 202501. Returns the complete statement-transactions
    # envelope; the financial sync service validates `code` and persists the
    # complete `data` payload for auditability.
    def fetch_order_statement_transactions(order_id)
      normalized_order_id = order_id.to_s.strip
      unless /\A\d+\z/.match?(normalized_order_id)
        raise ArgumentError, "TiktokAdapter#fetch_order_statement_transactions: order_id inválido"
      end

      shop_cipher = credentials[:shop_cipher].presence
      if shop_cipher.blank?
        raise AuthenticationError,
          "TiktokAdapter: shop_cipher ausente; reautorize a integração TikTok Shop"
      end

      path = "#{ORDER_STATEMENT_TRANSACTIONS_PATH}/#{normalized_order_id}/statement_transactions"
      # Segunda camada de proteção reativa — o throttle preventivo já fica no
      # loop de PendingFinancialSyncService#call; isto cobre o caso de um
      # rate limit acontecer mesmo assim (ex.: outro processo batendo na
      # mesma credencial ao mesmo tempo).
      with_rate_limit_retry { get(path, query_params: { shop_cipher: shop_cipher }) }
    end

    # Get Statements 202309. The API only exposes data after 2023-07-01 and
    # uses an opaque cursor. Return the original statement objects unchanged;
    # the small PaginatedPayload wrapper only adds the raw response pages for
    # audit logs and tests.
    def fetch_financial_statements(
      statement_time_ge:,
      statement_time_lt:,
      page_size: PAGE_SIZE,
      page_token: nil,
      payment_status: nil
    )
      records = PaginatedPayload.new
      cursor = page_token

      loop do
        response = fetch_financial_statements_page(
          statement_time_ge: statement_time_ge,
          statement_time_lt: statement_time_lt,
          page_size: page_size,
          page_token: cursor,
          payment_status: payment_status
        )
        records.raw_pages << response
        data = response.fetch("data")
        statements = Array(data["statements"])
        records.concat(statements)
        cursor = data["next_page_token"]
        # Página vazia é fim de paginação de verdade, mesmo se a TikTok ainda
        # mandar um next_page_token não-nulo — nunca continuar batendo na API
        # por um cursor que não avança.
        break if statements.empty? || cursor.blank?
      end

      records
    end

    # One page is public as well so the statement backfill can checkpoint
    # between requests without restarting an entire date interval.
    def fetch_financial_statements_page(
      statement_time_ge:,
      statement_time_lt:,
      page_size: PAGE_SIZE,
      page_token: nil,
      payment_status: nil
    )
      query_params = {
        statement_time_ge: statement_time_ge,
        statement_time_lt: statement_time_lt,
        page_size: page_size,
        page_token: page_token.presence,
        payment_status: payment_status.presence,
        sort_field: "statement_time",
        sort_order: "ASC"
      }.compact

      response = get(FINANCIAL_STATEMENTS_PATH, query_params: query_params)
      validate_finance_page!(response, "statements")
      response
    end

    # Get Transactions by Statement 202501. Like statements, this returns
    # raw transaction objects and retains every response page.
    def fetch_statement_transactions(statement_id:, page_size: PAGE_SIZE, page_token: nil)
      normalized_statement_id = statement_id.to_s.strip
      if normalized_statement_id.blank?
        raise ArgumentError, "TiktokAdapter#fetch_statement_transactions: statement_id inválido"
      end

      records = PaginatedPayload.new
      cursor = page_token

      loop do
        response = fetch_statement_transactions_page(
          statement_id: normalized_statement_id,
          page_size: page_size,
          page_token: cursor
        )
        records.raw_pages << response
        data = response.fetch("data")
        transactions = Array(data["transactions"])
        records.concat(transactions)
        cursor = data["next_page_token"]
        # Um statement PAID sem nenhuma transação (ou o fim real da
        # paginação) vem como página vazia — parar aqui, mesmo com
        # next_page_token preenchido, evita voltar a bater na mesma página
        # pra sempre.
        break if transactions.empty? || cursor.blank?
      end

      records
    end

    def fetch_statement_transactions_page(statement_id:, page_size: PAGE_SIZE, page_token: nil)
      normalized_statement_id = statement_id.to_s.strip
      if normalized_statement_id.blank?
        raise ArgumentError, "TiktokAdapter#fetch_statement_transactions: statement_id inválido"
      end

      shop_cipher = credentials[:shop_cipher].presence
      if shop_cipher.blank?
        raise AuthenticationError,
          "TiktokAdapter: shop_cipher ausente; reautorize a integração TikTok Shop"
      end

      path = "#{STATEMENT_TRANSACTIONS_PATH}/#{normalized_statement_id}/statement_transactions"
      response = get(
        path,
        query_params: {
          page_size: page_size,
          page_token: page_token.presence,
          sort_field: "order_create_time",
          sort_order: "ASC",
          shop_cipher: shop_cipher
        }.compact
      )
      validate_finance_page!(response, "transactions")
      response
    end

    # Search Target Collaborations — POST, paginated. collaboration_status
    # is required in the body (see AFFILIATE_COLLABORATION_STATUSES above);
    # page_size/page_token go in the query string, same split as
    # Order/Return search.
    def fetch_target_collaborations(collaboration_status:, page_token: nil, page_size: PAGE_SIZE)
      query_params = { page_size: page_size, page_token: page_token.presence }.compact
      body = post(
        AFFILIATE_TARGET_COLLABORATIONS_SEARCH_PATH,
        { collaboration_status: collaboration_status },
        query_params: query_params
      )
      body["data"] || {}
    end

    # Query Target Collaboration Detail — GET, returns the plan's creators[]
    # and products[] arrays. This is where AffiliateCreator rows come from.
    def fetch_target_collaboration_detail(target_collaboration_id:)
      id = target_collaboration_id.to_s.strip
      raise ArgumentError, "TiktokAdapter#fetch_target_collaboration_detail: id inválido" if id.blank?

      path = "/affiliate_seller/202508/target_collaborations/#{id}"
      body = get(path)
      body.dig("data", "target_collaboration") || {}
    end

    # Create Conversation with creator — POST, `only_need_conversation_id:
    # true` returns the existing conversation for that creator instead of
    # always creating a new one (confirmed in the Testing Tool response:
    # `is_new` tells the caller which happened).
    def create_conversation(creator_open_id:)
      id = creator_open_id.to_s.strip
      raise ArgumentError, "TiktokAdapter#create_conversation: creator_open_id inválido" if id.blank?

      body = post(AFFILIATE_CONVERSATIONS_PATH, { creator_open_id: id, only_need_conversation_id: true })
      body["data"] || {}
    end

    # Send IM Message — POST. Body shape CONFIRMED via the Partner Center
    # API Testing Tool's example curl and a real production call (tenant
    # Hidrabene, 2026-08-05: code 0, message_id populated) — NOT the shape
    # this method originally shipped with. `msg_type` is required at the
    # top level ("TEXT" is the only value this adapter sends); `content` is
    # a STRING holding a serialized JSON object with a single `content` key
    # — the real message text is doubly nested, not plain text:
    #   { "msg_type": "TEXT", "content": "{\"content\": \"hello\"}" }
    #
    # This endpoint is versioned 202412 in the path (not 202508 like the
    # other Affiliate Seller endpoints) — see
    # AFFILIATE_CONVERSATION_MESSAGES_PATH_PATTERN's comment. #affiliate_path?
    # only matches the /affiliate_seller/202508/ prefix, so this path
    # correctly gets no `version` query param added on top of the one
    # already in the URL.
    def send_message(conversation_id:, content:)
      id = conversation_id.to_s.strip
      raise ArgumentError, "TiktokAdapter#send_message: conversation_id inválido" if id.blank?

      path = "/affiliate_seller/202412/conversations/#{id}/messages"
      body = post(path, {
        msg_type: "TEXT",
        content: { content: content.to_s }.to_json
      })
      body["data"] || {}
    end

    # Get Conversation List — GET, paginated (page_token/next_page_token,
    # same cursor convention as everything else in this adapter).
    def fetch_conversations(page_token: nil, page_size: PAGE_SIZE)
      query_params = { page_size: page_size, page_token: page_token.presence }.compact
      body = get(AFFILIATE_CONVERSATIONS_PATH, query_params: query_params)
      body["data"] || {}
    end

    # Get Message in the Conversation — GET, singular "conversation" in the
    # path (not to be confused with AFFILIATE_CONVERSATIONS_PATH/
    # #fetch_conversations, which is plural and lists conversations, not
    # messages within one). CONFIRMED in production (tenant Hidrabene,
    # 2026-08-06): shop_cipher required in the query, page_size max 20 (the
    # API silently caps or rejects above that — this adapter defaults to
    # the confirmed max instead of guessing higher). Returns the raw "data"
    # hash unchanged — { "has_more" =>, "next_page_token" =>, "messages" =>
    # [{ "conversation_index" =>, "message_body" => { "id" =>,
    # "conversation_id" =>, "type" =>, "content" =>, "create_time" =>,
    # "sender_id" => } }] } — same as every other fetch_* here, this layer
    # doesn't normalize or parse the nested `content` JSON string; see
    # Integrations::Tiktok::AffiliateConversationSyncService for that (it
    # also has the AffiliateCreator needed to turn sender_id into a
    # direction, which this adapter has no access to).
    def fetch_conversation_messages(conversation_id:, page_token: nil, page_size: 20)
      id = conversation_id.to_s.strip
      raise ArgumentError, "TiktokAdapter#fetch_conversation_messages: conversation_id inválido" if id.blank?

      path = "/affiliate_seller/202412/conversation/#{id}/messages"
      query_params = { page_size: page_size, page_token: page_token.presence }.compact
      body = get(path, query_params: query_params)
      body["data"] || {}
    end

    # Get Latest Unread Messages — GET, a flat (non-paginated in the
    # confirmed response) list of the newest unread message per conversation.
    # unread_message_count here is PER CONVERSATION, not per message — see
    # the disclaimer surfaced in CampaignsTab.vue. This is the only signal
    # available for "did the creator see this"; there is no read timestamp
    # per message.
    def fetch_latest_unread_messages
      body = get(AFFILIATE_UNREAD_MESSAGES_PATH)
      body.dig("data", "newest_message_list") || []
    end

    private

    class PaginatedPayload < Array
      attr_reader :raw_pages

      def initialize
        super
        @raw_pages = []
      end
    end

    def validate_finance_page!(response, collection_key)
      unless response.is_a?(Hash) && response["code"] == 0
        code = response.is_a?(Hash) ? response["code"] : nil
        message = response.is_a?(Hash) ? response["message"] : nil
        raise ApiError,
          "TiktokAdapter Finance API: code=#{code.inspect} message=#{message.inspect}"
      end

      data = response["data"]
      # TikTok pode omitir a chave ou devolver null pra esse array quando não
      # há registro nenhum (ex: statement PAID sem transação) — isso é uma
      # página vazia válida, não uma resposta malformada. Só um valor de tipo
      # errado (string, hash, etc.) é de fato inválido.
      unless data.is_a?(Hash) && (data[collection_key].nil? || data[collection_key].is_a?(Array))
        raise ApiError,
          "TiktokAdapter Finance API: data.#{collection_key} inválido"
      end
    end

    # Both shop-videos endpoints take the same pair of dates and reject a
    # range over SHOP_VIDEOS_MAX_RANGE_DAYS — checked here so a caller bug fails fast with a
    # clear message instead of a TikTok error code.
    def shop_videos_date_range(date_from, date_to)
      from = date_from.to_date
      to = date_to.to_date
      raise ArgumentError, "TiktokAdapter: date_from depois de date_to" if from > to
      if (to - from).to_i + 1 > SHOP_VIDEOS_MAX_RANGE_DAYS
        raise ArgumentError, "TiktokAdapter: a API de vídeos aceita no máximo #{SHOP_VIDEOS_MAX_RANGE_DAYS} dias por chamada"
      end

      { start_date_ge: from.iso8601, end_date_lt: (to + 1.day).iso8601 }
    end

    def post(path, body, query_params: {})
      timestamp = Time.now.to_i
      encoded_body = encode_json_body(body)
      params = {
        app_key: credentials[:app_key],
        timestamp: timestamp
      }.merge(query_params.compact).merge(shop_scoped_query_params(path))
      params[:sign] = sign(path, params, encoded_body)

      response = connection(BASE_URL).post(path) do |req|
        req.params = params
        req.headers["x-tts-access-token"] = credentials[:access_token]
        req.headers["Content-Type"] = "application/json"
        req.body = encoded_body
      end

      parsed = handle_response(response)
      raise_on_body_error(parsed, path, response)
      parsed
    end

    # Same signing scheme as #post, but with no JSON body appended to the
    # signable string (GET endpoints sign only path + query params).
    def get(path, query_params: {})
      params = {
        app_key: credentials[:app_key],
        timestamp: Time.now.to_i
      }.merge(query_params.compact).merge(shop_scoped_query_params(path)).merge(warehouse_compat_params(path))
      params[:sign] = sign(path, params)

      response = connection(BASE_URL).get(path) do |req|
        req.params = params
        req.headers["x-tts-access-token"] = credentials[:access_token]
        req.headers["Content-Type"] = "application/json"
      end

      parsed = handle_response(response)
      raise_on_body_error(parsed, path, response)
      parsed
    end

    def normalize_warehouse(raw)
      {
        id: raw["id"],
        name: raw["name"],
        effect_status: raw["effect_status"],
        type: raw["type"],
        is_default: raw["is_default"]
      }
    end

    # Memoized per adapter instance, same reasoning as
    # ShopifyAdapter#resolve_location_id: a batch of writes in one run
    # pays for this lookup once, not once per SKU.
    #
    # type == "SALES_WAREHOUSE" is filtered in as a documented ASSUMPTION,
    # not a confirmed rule — the only real payload seen (Hidrabene, one
    # warehouse) is SALES_WAREHOUSE, and TikTok's own seller docs describe
    # other warehouse kinds (e.g. reverse-logistics/returns) existing on an
    # account, which would be wrong to write sellable stock into. If a
    # real multi-warehouse account turns out to have SALES_WAREHOUSE
    # entries this filter wrongly excludes, that's the thing to revisit.
    #
    # Never picks a warehouse arbitrarily: 0 candidates, or more than one
    # with no single is_default: true among them, raises ApiError with the
    # count and ids instead of guessing — same rule as Shopify's ambiguous
    # location check.
    def resolve_warehouse_id
      @warehouse_id ||= begin
        candidates = fetch_warehouses.select { |w| w[:effect_status] == "ENABLED" && w[:type] == "SALES_WAREHOUSE" }

        chosen = candidates.size == 1 ? candidates.first : single_default_among(candidates)

        unless chosen
          raise ApiError,
            "TiktokAdapter#update_stock: expected exactly one enabled sales warehouse (or exactly one marked " \
            "is_default among several), found #{candidates.size} candidate(s) (ids: #{candidates.map { |w| w[:id] }.join(', ')}) " \
            "— pick one explicitly instead of guessing"
        end

        chosen[:id]
      end
    end

    def single_default_among(candidates)
      return nil if candidates.size <= 1

      defaults = candidates.select { |w| w[:is_default] }
      defaults.size == 1 ? defaults.first : nil
    end

    def shop_scoped_query_params(path)
      unless SHOP_SCOPED_PATHS.include?(path) ||
          path.match?(INVENTORY_UPDATE_PATH_PATTERN) ||
          path.match?(RETURN_RECORDS_PATH_PATTERN) ||
          path.match?(AFFILIATE_TARGET_COLLABORATION_DETAIL_PATH_PATTERN) ||
          path.match?(AFFILIATE_CONVERSATION_MESSAGES_PATH_PATTERN) ||
          path.match?(AFFILIATE_CONVERSATION_GET_MESSAGES_PATH_PATTERN)
        return {}
      end

      shop_cipher = credentials[:shop_cipher].presence
      if shop_cipher.blank?
        raise AuthenticationError,
          "TiktokAdapter: shop_cipher ausente; reautorize a integração TikTok Shop"
      end

      params = { shop_cipher: shop_cipher }
      params[:version] = "202508" if affiliate_path?(path)
      params
    end

    # Affiliate Seller API endpoints reject calls that omit an explicit
    # `version` query param with code 36009004 "Invalid API version" —
    # confirmed in production (tenant Hidrabene, 2026-08-05): every
    # affiliate campaign message (create_conversation/send_message/
    # fetch_target_collaborations/fetch_target_collaboration_detail/
    # fetch_conversations/fetch_latest_unread_messages) was failing 100%
    # until this was added. Same pattern as #warehouse_compat_params
    # (a path already carrying its version in the URL still needing it
    # duplicated as a query param).
    def affiliate_path?(path)
      path.start_with?("/affiliate_seller/202508/")
    end

    # Get Warehouse List 202309 still enforces the legacy-era signed
    # parameter set despite living under a /202309/ path — confirmed
    # 2026-07-22 by diffing a manually-built curl that succeeded against
    # the real API for this exact path against what this method was
    # sending. The working call had `access_token` as an explicit query
    # param (in addition to the x-tts-access-token header), `version`
    # (matching the path's own version), and `shop_id` present even as an
    # empty string — none of which this adapter was sending, which is why
    # every call here failed with a scope-shaped 401 even though
    # granted_scopes actually contains the right scope. `access_token` is
    # excluded from the signed base by #sign either way (see
    # TiktokRequestSigning#tiktok_sign), same as the working curl's own
    # sign; `version`/`shop_id` do get signed. Scoped to just this path —
    # product/order 202309 endpoints work fine today without any of this
    # and shouldn't get it added speculatively.
    def warehouse_compat_params(path)
      return {} unless path == WAREHOUSE_LIST_PATH

      { access_token: credentials[:access_token], version: "202309", shop_id: "" }
    end

    # TikTok Shop's API returns HTTP 200 for most application-level errors
    # too, encoding the real outcome in the response body's `code` field
    # (0 = success). The 105xxx family covers auth/permission failures
    # (invalid/expired token, missing scope — 105005 already seen in
    # production); scope errors get an explicit reauthorization hint so the
    # sync log tells the operator what to do.
    def raise_on_body_error(body, path = nil, response = nil)
      code = body["code"]
      return if code.nil? || code.zero?

      message = body["message"].to_s
      downcased = message.downcase
      where = path ? " em #{path}" : ""

      if PERMISSION_ERROR_KEYWORDS.any? { |k| downcased.include?(k) }
        raise AuthenticationError,
          "TiktokAdapter: sem permissão/escopo#{where} (code #{code}: #{message}) — " \
          "ative o escopo correspondente no Partner Center (ex: Order Information) e reconecte o TikTok Shop"
      elsif AUTH_ERROR_CODES.cover?(code.to_i) || AUTH_ERROR_KEYWORDS.any? { |k| downcased.include?(k) }
        raise AuthenticationError, "TiktokAdapter: credenciais rejeitadas#{where} (code #{code}: #{message})"
      elsif RATE_LIMIT_KEYWORDS.any? { |k| downcased.include?(k) }
        raise RateLimitError.new(
          "TiktokAdapter: #{message} (code #{code})",
          retry_after: response&.headers&.[]("retry-after")&.to_i
        )
      else
        raise ApiError, "TiktokAdapter: #{message} (code #{code})"
      end
    end

    # HMAC-SHA256 over app_secret + path + sorted signed query params +
    # JSON body + app_secret. TikTok explicitly excludes `sign` and
    # `access_token`; for API version 202309+ the token is a header.
    def sign(path, params, encoded_body = nil)
      tiktok_sign(path, params, app_secret: credentials[:app_secret], encoded_body: encoded_body)
    end

    def encode_json_body(body)
      tiktok_json_body(body)
    end
  end
end
