module Devolucoes
  # Turns the query string of the devoluções API (Api::Devolucoes::V1) into
  # TikTok's Search Returns / Search Cancellations body filters and query
  # params. Raises Invalid with a message meant for the API consumer.
  #
  # Dates accept:
  #   - YYYY-MM-DD  → whole day in America/Sao_Paulo (the *_to day is
  #                   included: created_to=2026-12-20 means "< 2026-12-21 00:00")
  #   - ISO 8601 datetime (2026-12-20T15:00:00-03:00) → that exact instant
  #   - Unix seconds (1766246400)
  class TiktokSearchParams
    class Invalid < StandardError; end

    TIME_ZONE = "America/Sao_Paulo".freeze
    ENUM_FORMAT = /\A[A-Z_]+\z/
    ID_FORMAT = /\A\d{1,20}\z/
    MAX_LIST = 50
    SORT_FIELDS = %w[create_time update_time].freeze
    SORT_ORDERS = %w[ASC DESC].freeze

    RETURNS = {
      list_params: { status: :return_status, type: :return_types, order_id: :order_ids, return_id: :return_ids },
      page_size_range: 10..50
    }.freeze
    CANCELLATIONS = {
      list_params: { status: :cancel_status, type: :cancel_types, order_id: :order_ids, cancel_id: :cancel_ids },
      page_size_range: 1..50
    }.freeze

    def self.for_returns(params)
      new(params, RETURNS).call
    end

    def self.for_cancellations(params)
      new(params, CANCELLATIONS).call
    end

    def initialize(params, config)
      @params = params
      @config = config
    end

    # => { filters: {...body...}, page_size:, page_token:, sort_field:, sort_order: }
    def call
      filters = {}

      @config[:list_params].each do |param, tiktok_key|
        values = list(param)
        next if values.empty?

        format = tiktok_key.to_s.end_with?("_ids") ? ID_FORMAT : ENUM_FORMAT
        bad = values.reject { |v| v.match?(format) }
        raise Invalid, "#{param} inválido: #{bad.first(3).join(', ')}" if bad.any?

        filters[tiktok_key] = values.map { |v| format == ENUM_FORMAT ? v.upcase : v }
      end

      add_time_range(filters, "create_time", :created_from, :created_to)
      add_time_range(filters, "update_time", :updated_from, :updated_to)

      {
        filters: filters,
        page_size: page_size,
        page_token: @params[:page_token].presence,
        sort_field: pick(:sort_by, SORT_FIELDS, "create_time"),
        sort_order: pick(:sort_order, SORT_ORDERS, "DESC")
      }
    end

    private

    def list(param)
      raw = @params[param]
      values = (raw.is_a?(Array) ? raw : raw.to_s.split(",")).map { |v| v.to_s.strip }.reject(&:blank?)
      values = values.map(&:upcase) unless param.to_s.end_with?("_id")
      raise Invalid, "#{param}: no máximo #{MAX_LIST} valores" if values.size > MAX_LIST

      values.uniq
    end

    def add_time_range(filters, field, from_param, to_param)
      from = parse_time(from_param, edge: :start)
      to = parse_time(to_param, edge: :end)
      raise Invalid, "#{from_param} depois de #{to_param}" if from && to && from >= to

      filters[:"#{field}_ge"] = from if from
      filters[:"#{field}_lt"] = to if to
    end

    # Returns Unix seconds. edge: :end makes a bare date exclusive-next-day.
    def parse_time(param, edge:)
      raw = @params[param].to_s.strip
      return nil if raw.blank?

      zone = ActiveSupport::TimeZone[TIME_ZONE]
      if raw.match?(/\A\d{9,11}\z/)
        raw.to_i
      elsif raw.match?(/\A\d{4}-\d{2}-\d{2}\z/)
        day = Date.iso8601(raw)
        day += 1 if edge == :end
        zone.local(day.year, day.month, day.day).to_i
      else
        Time.iso8601(raw).to_i
      end
    rescue ArgumentError, Date::Error
      raise Invalid, "#{param} inválido: use YYYY-MM-DD, data-hora ISO 8601 ou Unix em segundos"
    end

    def page_size
      range = @config[:page_size_range]
      raw = @params[:page_size].presence
      return range.max if raw.nil?

      value = Integer(raw.to_s, 10)
      raise Invalid, "page_size deve estar entre #{range.min} e #{range.max}" unless range.cover?(value)

      value
    rescue ArgumentError
      raise Invalid, "page_size deve ser um número entre #{range.min} e #{range.max}"
    end

    def pick(param, allowed, default)
      raw = @params[param].to_s.strip
      return default if raw.blank?

      value = param == :sort_order ? raw.upcase : raw.downcase
      raise Invalid, "#{param} deve ser um de: #{allowed.join(', ')}" unless allowed.include?(value)

      value
    end
  end
end
