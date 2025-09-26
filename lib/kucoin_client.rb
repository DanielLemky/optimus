require "httparty"
require "openssl"
require "base64"
require "debug"

class KucoinClient
  BASE_URL = "https://api.kucoin.com"
  DEFAULT_SYMBOL_RULE = {
    "min_size" => 0.00000001,
    "increment" => 0.00000001,
    "quote_increment" => 0.000001
  }.freeze

  def initialize(api_key: nil, api_secret: nil, api_passphrase: nil, logger: nil)
    @logger = logger
    @api_key = api_key || ENV["KUCOIN_API_KEY"]
    @api_secret = api_secret || ENV["KUCOIN_API_SECRET"]
    @api_passphrase = api_passphrase || ENV["KUCOIN_API_PASSPHRASE"]
    raise "Missing KuCoin API credentials" unless @api_key && @api_secret && @api_passphrase
    begin
      @symbol_rules = fetch_symbol_rules
      debug_pairs = %w[ETH-USDT ADA-USDT SOL-USDT LTC-USDT DOGE-USDT SHIB-USDT PEPE-USDT FLOKI-USDT BTC-USDT WIF-USDT AVAX-USDT]
      message = "Key symbol rules: #{@symbol_rules.select { |k, _| debug_pairs.include?(k) }.map { |k, v| [k, v.slice('min_size', 'increment', 'quote_increment')] }.to_h.inspect}"
      @logger&.info(message)
    rescue StandardError => e
      @logger&.warning("Failed to fetch symbol rules: #{e.message}")
      @symbol_rules = {}
    end
  end

  def get_candles(pair, interval = "1min", limit = 60)
    response = HTTParty.get(
      "#{BASE_URL}/api/v1/market/candles",
      query: { symbol: pair, type: interval, limit: limit }
    )
    if response.success?
      response.parsed_response["data"].map do |candle|
        { time: Time.at(candle[0].to_i), open: candle[1].to_f, close: candle[2].to_f,
          high: candle[3].to_f, low: candle[4].to_f, volume: candle[5].to_f }
      end.reverse
    else
      raise "KuCoin API error: #{response.code} - #{response.body}"
    end
  end

  def place_order(pair, side, amount = nil, funds = nil, price = nil)
    endpoint = "/api/v1/orders"
    timestamp = (Time.now.to_i * 1000).to_s
    rules = symbol_rule_for(pair)
    min_size = rules["min_size"]
    increment = rules["increment"]
    quote_increment = rules["quote_increment"]

    params = {
      clientOid: "optimus-#{timestamp}",
      side: side,
      symbol: pair,
      type: price ? "limit" : "market"
    }

    if price  # Limit order
      @logger&.info("Placing limit #{side} order for #{pair}: amount=#{amount}, price=#{price}")
      adjusted_amount = [amount, min_size].max
      adjusted_amount = format("%.#{decimal_places(increment)}f", adjusted_amount.to_f)
      params[:size] = adjusted_amount.to_s
      params[:price] = price.to_s
    elsif side == "buy" && funds  # Market buy with funds
      @logger&.info("Placing market buy order for #{pair}: funds=#{funds}, quote_increment=#{quote_increment}")
      adjusted_funds = (funds / quote_increment).round * quote_increment
      params[:funds] = adjusted_funds.to_s
    else  # Market sell or fallback
      @logger&.info("Placing market #{side} order for #{pair}: amount=#{amount}, min_size=#{min_size}, increment=#{increment}")
      adjusted_amount = [amount, min_size].max
      adjusted_amount = format("%.#{decimal_places(increment)}f", adjusted_amount.to_f)
      params[:size] = adjusted_amount.to_s
    end

    headers = sign_request(endpoint, params, timestamp)
    response = HTTParty.post(
      "#{BASE_URL}#{endpoint}",
      body: params.to_json,
      headers: headers
    )
    @logger&.info("Order response for #{pair}: #{response.parsed_response.inspect}")
    response
  end

  def get_account_balances(type = nil)
    endpoint = "/api/v1/accounts"
    timestamp = (Time.now.to_i * 1000).to_s
    params = {}
    headers = sign_request(endpoint, params, timestamp, "GET")
    response = HTTParty.get(
      "#{BASE_URL}#{endpoint}",
      headers: headers
    )
    if response.success?
      accounts = response.parsed_response["data"].map do |account|
        {
          currency: account["currency"],
          available: account["available"].to_f,
          holds: account["holds"].to_f,
          type: account["type"]
        }
      end
      type ? accounts.select { |acc| acc[:type] == type } : accounts
    else
      raise "Failed to fetch balances: #{response.code} - #{response.body}"
    end
  end

  def get_open_orders
    endpoint = "/api/v1/orders"
    timestamp = (Time.now.to_i * 1000).to_s
    params = { status: "active" }
    headers = sign_request(endpoint, params, timestamp, "GET")
    response = HTTParty.get(
      "#{BASE_URL}#{endpoint}",
      query: params,
      headers: headers
    )
    response.success? ? response.parsed_response["items"] : []
  end

  def get_order(order_id)
    endpoint = "/api/v1/orders/#{order_id}"
    timestamp = (Time.now.to_i * 1000).to_s
    headers = sign_request(endpoint, {}, timestamp, "GET")
    response = HTTParty.get(
      "#{BASE_URL}#{endpoint}",
      headers: headers
    )
    if response.success?
      response.parsed_response["data"]
    else
      @logger&.error("Failed to fetch order #{order_id}: #{response.code} - #{response.body}")
      nil
    end
  rescue StandardError => e
    @logger&.error("Error fetching order #{order_id}: #{e.message}")
    nil
  end

  def fetch_symbol_rules
    response = HTTParty.get("#{BASE_URL}/api/v1/symbols")
    if response.success?
      response.parsed_response["data"].each_with_object({}) do |symbol, hash|
        next unless symbol["enableTrading"]
        min_size = symbol["baseMinSize"]&.to_f || 0.0
        increment = symbol["baseIncrement"]
        quote_increment = symbol["quoteIncrement"]&.to_f || 0.0
        hash[symbol["symbol"]] = {
          "min_size" => min_size > 0 ? min_size : 0.00000001,
          "increment" => increment,
          "quote_increment" => quote_increment > 0 ? quote_increment : 0.000001
        }
      end
    else
      raise "Failed to fetch symbol rules: #{response.code} - #{response.body}"
    end
  end

  def symbol_rule_for(pair)
    @symbol_rules[pair] || DEFAULT_SYMBOL_RULE
  end

  private

  def decimal_places(float)
    decimal_part = float.to_s.split('.')[1]
    decimal_part ? decimal_part.length : 0
  end

  def sign_request(endpoint, params, timestamp, method = "POST")
    method = method.upcase
    signature_string = if method == "POST"
                        timestamp + method + endpoint + params.to_json
                      else
                        timestamp + method + endpoint
                      end
    hmac_sign = OpenSSL::HMAC.digest("sha256", @api_secret.encode("utf-8"), signature_string.encode("utf-8"))
    signing = Base64.encode64(hmac_sign)
    passphrase = Base64.strict_encode64(OpenSSL::HMAC.digest("sha256", @api_secret, @api_passphrase))
    {
      "KC-API-KEY" => @api_key,
      "KC-API-SIGN" => signing,
      "KC-API-TIMESTAMP" => timestamp,
      "KC-API-PASSPHRASE" => passphrase,
      "KC-API-KEY-VERSION" => "2",
      "Content-Type" => "application/json"
    }
  end
end
