require "httparty"
require "openssl"
require "base64"

class KucoinClient
  BASE_URL = "https://api.kucoin.com"

  def initialize(api_key = nil, api_secret = nil, api_passphrase = nil)
    @api_key = api_key || ENV["KUCOIN_API_KEY"]
    @api_secret = api_secret || ENV["KUCOIN_API_SECRET"]
    @api_passphrase = api_passphrase || ENV["KUCOIN_API_PASSPHRASE"]
    raise "Missing KuCoin API credentials" unless @api_key && @api_secret && @api_passphrase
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

  def place_order(pair, side, amount, price = nil)
    endpoint = "/api/v1/orders"
    timestamp = (Time.now.to_i * 1000).to_s
    params = {
      clientOid: "optimus-#{timestamp}",
      side: side,
      symbol: pair,
      type: price ? "limit" : "market",
      size: amount.to_s
    }
    params[:price] = price.to_s if price

    headers = sign_request(endpoint, params, timestamp)
    response = HTTParty.post(
      "#{BASE_URL}#{endpoint}",
      body: params.to_json,
      headers: headers
    )

    if response.success?
      true
    else
      raise "Order failed: #{response.code} - #{response.body}"
    end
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

  private

  def sign_request(endpoint, params, timestamp, method = "POST")
    method = method.upcase
    if method == "POST"
      signature_string = timestamp + method + endpoint + params.to_json
    else
      signature_string = timestamp + method + endpoint
    end
    hmac_sign = OpenSSL::HMAC.digest(
      "sha256",
      @api_secret.encode("utf-8"),
      signature_string.encode("utf-8")
    )
    signing = Base64.encode64(hmac_sign)
    passphrase = Base64.strict_encode64(
      OpenSSL::HMAC.digest("sha256", @api_secret, @api_passphrase)
    )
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
