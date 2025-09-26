require "httparty"
require "json"

class GrokClient
  BASE_URL = "https://api.x.ai/v1/".freeze

  attr_reader :logger

  def initialize(config:, api_key: nil, logger: nil)
    @config = config
    @api_key = api_key || ENV["GROK_API_KEY"]
    @logger = logger
    raise "Missing Grok API key" unless @api_key
  end

  def analyze_market(data)
    prompt = build_prompt(data)
    body = {
      model: "grok-4-fast-non-reasoning",
      messages: [{ role: "user", content: prompt }],
      max_tokens: 300,
      response_format: json_response_schema
    }
    response = HTTParty.post(
      "#{BASE_URL}chat/completions",
      body: body.to_json,
      headers: {
        "Authorization" => "Bearer #{@api_key}",
        "Content-Type" => "application/json"
      }
    )

    if response.success?
      signals = parse_response(response.parsed_response, data.keys)
      log_decision(prompt, response.parsed_response, signals)
      signals
    else
      raise "Grok API error: #{response.code} - #{response.body}"
    end
  rescue MissingTargetsError => e
    @logger&.warning("Grok response missing targets for: #{e.pairs.join(', ')}")
    raise e
  rescue StandardError => e
    @logger&.error("Grok API failed: #{e.message}")
    fallback = data.keys.each_with_object({}) do |pair, acc|
      acc[pair] = { action: "hold", target_price: nil }
    end
    log_decision(prompt, { error: e.message }, fallback) if prompt
    fallback
  end

  private

  def build_prompt(data)
    trade_settings = @config.trade_settings
    candle_count = trade_settings["candle_count"]
    interval = trade_settings["candle_interval"]
    interval_minutes = {"1min" => 1, "5min" => 5, "15min" => 15, "30min" => 30, "1hour" => 60}[interval] || 1
    total_minutes = candle_count * interval_minutes

    data_str = data.map do |pair, info|
      trend = info[:trend]
      current_price = info[:current_price]
      volume_change = info[:volume_change]
      positions = info[:positions]
      contexts = info[:contexts]
      position_str = if positions
        "\nPositions:\n" + positions.map do |p|
          entry_price = p[:entry_price] || current_price
          target = p[:target_price]
          target_clause = target ? " target #{target}" : ""
          "Bought #{p[:amount]} #{pair} at #{entry_price}#{target_clause} on #{p[:entry_time]}"
        end.join("\n")
      else
        ""
      end
      context_str = format_contexts(contexts)
      "#{pair}: Trend (last #{total_minutes} min): #{trend}%, Volume Change: #{volume_change}%, Current Price: #{current_price}#{context_str}#{position_str}"
    end.join("\n")

    @config.grok_prompt
      .sub("%{data_str}", data_str)
      .sub("%{total_minutes}", total_minutes.to_s)
      .sub("%{candle_count}", candle_count.to_s)
  end

  def format_contexts(contexts)
    return "" unless contexts.is_a?(Hash) && contexts.any?

    summary = contexts.map do |interval, snapshot|
      trend = snapshot[:trend]
      volatility = snapshot[:volatility]
      "#{interval}: trend #{trend}% vol #{volatility}%"
    end.join(" | ")

    "\nHigher-Timeframe: #{summary}"
  end

  def parse_response(response, pairs)
    content = response["choices"]&.first&.dig("message", "content")
    raise "Missing Grok response content" unless content

    payload = content.is_a?(String) ? JSON.parse(content) : content
    signal_items = payload.is_a?(Hash) ? payload["signals"] || [] : []
    missing_targets = []

    signals = {}
    signal_items.each do |item|
      pair = item["pair"]
      action = item["action"]&.downcase
      unless %w[buy sell hold].include?(action)
        @logger&.warning("Grok returned invalid action '#{item['action']}' for #{pair}")
        next
      end
      target = item.key?("target") ? item["target"] : item["target_price"]
      next unless pair && pairs.include?(pair)

      target_price = target ? target.to_f : nil
      if action == "buy" && (target_price.nil? || target_price <= 0)
        missing_targets << pair
        next
      end

      signals[pair] = {
        action: action,
        target_price: target_price
      }
    end

    pairs.each do |pair|
      signals[pair] ||= { action: "hold", target_price: nil }
    end

    raise MissingTargetsError.new(missing_targets) if missing_targets.any?

    signals
  end

  def log_decision(prompt, response, signals)
    timestamp = Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
    log_entry = <<~LOG
      [#{timestamp}]
      Signals: #{signals.to_json}
      ---
    LOG
    File.open("logs/grok_decisions.log", "a") { |f| f.puts log_entry }
  end

  def json_response_schema
    {
      type: "json_schema",
      json_schema: {
        name: "signal_response",
        schema: {
          type: "object",
          required: ["signals"],
          properties: {
            signals: {
              type: "array",
              items: {
                type: "object",
                required: ["pair", "action"],
                properties: {
                  pair: { type: "string" },
                  action: { type: "string", enum: %w[buy sell hold] },
                  target: { anyOf: [{ type: "number" }, { type: "null" }] }
                },
                additionalProperties: false
              }
            }
          },
          additionalProperties: false
        }
      }
    }
  end

  class MissingTargetsError < StandardError
    attr_reader :pairs

    def initialize(pairs)
      super("Missing targets for: #{pairs.join(', ')}")
      @pairs = pairs
    end
  end
end
