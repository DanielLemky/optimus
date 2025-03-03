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
    timestamp = (Time.now.to_f * 1000).to_i.to_s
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
      puts "Placed #{side} order for #{amount} #{pair} at #{price || 'market'}"
      true
    else
      raise "Order failed: #{response.code} - #{response.body}"
    end
  end

  def get_recent_orders(pair)
    endpoint = "/api/v1/limit/orders"
    timestamp = (Time.now.to_f * 1000).to_i.to_s
    params = {
      symbol: pair,
      status: "done",
      startAt: (Time.now - 24*60*60).to_i * 1000,
      endAt: Time.now.to_i * 1000
    }
    headers = sign_request(endpoint, params, timestamp, "GET")
    response = HTTParty.get(
      "#{BASE_URL}#{endpoint}",
      query: params,
      headers: headers
    )
    if response.success?
      response.parsed_response["items"].map do |order|
        {
          "side" => order["side"],
          "price" => order["price"] || (order["dealFunds"].to_f / order["dealSize"].to_f),
          "size" => order["size"],
          "time" => Time.at(order["createdAt"] / 1000).utc.to_s,
          "status" => order["isActive"] ? "open" : "filled"
        }
      end
    else
      raise "Failed to fetch orders: #{response.code} - #{response.body}"
    end

    private

    def sign_request(endpoint, params, timestamp, method = "POST")
      method = method.upcase
      str_to_sign = timestamp + method + endpoint + (method == "POST" ? params.to_json : params.to_query)
      signature = Base64.strict_encode64(
        OpenSSL::HMAC.digest("sha256", @api_secret, str_to_sign)
      )
      passphrase = Base64.strict_encode64(
        OpenSSL::HMAC.digest("sha256", @api_secret, @api_passphrase)
      )
      {
        "KC-API-KEY" => @api_key,
        "KC-API-SIGN" => signature,
        "KC-API-TIMESTAMP" => timestamp,
        "KC-API-PASSPHRASE" => passphrase,
        "KC-API-KEY-VERSION" => "2",
        "Content-Type" => "application/json"
      }
    end
  end
end
