require "httparty"
require "json"

class GrokClient
  BASE_URL = "https://api.x.ai/v1/".freeze

  attr_reader :logger

  def initialize(config:, api_key: nil, logger: nil, alert_notifier: nil)
    @config = config
    @api_key = api_key || ENV["GROK_API_KEY"]
    @logger = logger
    @alert_notifier = alert_notifier
    raise "Missing Grok API key" unless @api_key
  end

  def market_exam(pair:, payload:)
    prompt = compile_prompt(@config.grok_market_exam_prompt, pair: pair, data_str: payload[:summary], total_minutes: payload[:total_minutes].to_s)
    request_grok(prompt: prompt, schema: market_exam_schema, stage: "market_exam", pair: pair)
  end

  def target_zones(pair:, payload:)
    prompt = compile_prompt(@config.grok_target_zone_prompt, pair: pair, data_str: payload[:summary], total_minutes: payload[:total_minutes].to_s)
    request_grok(prompt: prompt, schema: target_zone_schema, stage: "target_zone", pair: pair)
  end

  def trade_signal(pair:, payload:)
    prompt = compile_prompt(@config.grok_signal_prompt, pair: pair, data_str: payload[:summary], total_minutes: payload[:total_minutes].to_s)
    response = request_grok(prompt: prompt, schema: signal_schema, stage: "signal", pair: pair)
    return nil unless response

    action = response["action"]&.downcase
    target = response.key?("target") ? response["target"] : response["target_price"]
    stop = response["stop"] || response["stop_loss"] || response["stopPrice"]
    confidence = response["confidence"]
    notes = response["notes"]

    unless %w[buy sell hold].include?(action)
      @logger&.warning("Grok returned invalid action '#{response['action']}' for #{pair}")
      return nil
    end

    if action == "buy" && (!target || target.to_f <= 0)
      raise MissingTargetsError.new([pair])
    end

    {
      action: action,
      target_price: target ? target.to_f : nil,
      stop_price: stop ? stop.to_f : nil,
      confidence: confidence ? confidence.to_f : nil,
      notes: notes
    }
  rescue MissingTargetsError => e
    @logger&.warning("Grok signal missing target for #{pair}")
    raise e
  end

  private

  def compile_prompt(template, replacements)
    prompt = template.dup
    replacements.each do |key, value|
      prompt = prompt.gsub("%{#{key}}", value)
    end
    prompt
  end

  def request_grok(prompt:, schema:, stage:, pair:)
    body = {
      model: "grok-4-fast-non-reasoning",
      messages: [{ role: "user", content: prompt }],
      max_tokens: 600,
      response_format: schema
    }

    response = HTTParty.post(
      "#{BASE_URL}chat/completions",
      body: body.to_json,
      headers: {
        "Authorization" => "Bearer #{@api_key}",
        "Content-Type" => "application/json"
      }
    )

    unless response.success?
      handle_failed_response(stage, pair, response)
      raise "Grok API error: #{response.code} - #{response.body}"
    end

    content = response.parsed_response.dig("choices", 0, "message", "content")
    raise "Missing Grok response content" unless content

    result = content.is_a?(String) ? JSON.parse(content) : content
    log_stage_decision(stage, pair, prompt, result)
    result
  rescue JSON::ParserError => e
    @logger&.error("Grok #{stage} JSON parse failure for #{pair}: #{e.message}")
    nil
  rescue StandardError => e
    @logger&.error("Grok #{stage} failed for #{pair}: #{e.message}")
    handle_standard_error(stage, pair, e)
    nil
  end

  def log_stage_decision(stage, pair, prompt, result)
    timestamp = Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
    log_entry = <<~LOG
      [#{timestamp}] stage=#{stage} pair=#{pair}
      Prompt: #{prompt}
      Result: #{result.to_json}
      ---
    LOG
    File.open("logs/grok_decisions.log", "a") { |f| f.puts log_entry }
  end

  def market_exam_schema
    {
      type: "json_schema",
      json_schema: {
        name: "market_exam",
        schema: {
          type: "object",
          required: ["pair", "bias", "support_levels", "resistance_levels"],
          properties: {
            pair: { type: "string" },
            bias: { type: "string", enum: %w[bullish bearish neutral] },
            support_levels: {
              type: "array",
              items: { type: "number" },
              minItems: 1,
              maxItems: 4
            },
            resistance_levels: {
              type: "array",
              items: { type: "number" },
              minItems: 1,
              maxItems: 4
            },
            volatility: { type: "string" },
            momentum: { type: "string" },
            notes: { type: "string" }
          },
          additionalProperties: false
        }
      }
    }
  end

  def target_zone_schema
    {
      type: "json_schema",
      json_schema: {
        name: "target_zones",
        schema: {
          type: "object",
          required: ["pair", "bias", "support_zones", "resistance_zones"],
          properties: {
            pair: { type: "string" },
            bias: { type: "string", enum: %w[bullish bearish neutral] },
            support_zones: {
              type: "array",
              items: {
                type: "object",
                required: ["level", "confidence"],
                properties: {
                  level: { type: "number" },
                  confidence: { type: "number" }
                },
                additionalProperties: false
              },
              minItems: 1
            },
            resistance_zones: {
              type: "array",
              items: {
                type: "object",
                required: ["level", "confidence"],
                properties: {
                  level: { type: "number" },
                  confidence: { type: "number" }
                },
                additionalProperties: false
              },
              minItems: 1
            },
            notes: { type: "string" }
          },
          additionalProperties: false
        }
      }
    }
  end

  def signal_schema
    {
      type: "json_schema",
      json_schema: {
        name: "trade_signal",
        schema: {
          type: "object",
          required: ["pair", "action", "target", "stop", "confidence"],
          properties: {
            pair: { type: "string" },
            action: { type: "string", enum: %w[buy sell hold] },
            target: { anyOf: [{ type: "number" }, { type: "null" }] },
            stop: { anyOf: [{ type: "number" }, { type: "null" }] },
            confidence: { type: "number" },
            notes: { type: "string" }
          },
          additionalProperties: false
        }
      }
    }
  end

  def handle_failed_response(stage, pair, response)
    body_text = response.body.to_s
    notify_credit_issue(stage, pair, response.code.to_i, body_text)
  end

  def handle_standard_error(stage, pair, error)
    message = error.message.to_s
    notify_credit_issue(stage, pair, nil, message)
  end

  def notify_credit_issue(stage, pair, code, message)
    return unless @alert_notifier&.enabled?

    text = message.to_s.downcase
    return unless text.include?("insufficient") || text.include?("credit") || code == 402

    timestamp = Time.now.utc.strftime('%H:%M • %d %b %Y UTC')
    payload = [
      timestamp,
      "**Grok Credit Alert**",
      "Stage: #{stage}",
      (pair ? "Pair: #{pair}" : nil),
      (code ? "Code: #{code}" : nil),
      "Message: #{message}"
    ].compact.join("\n")
    @alert_notifier.notify(payload)
  end

  class MissingTargetsError < StandardError
    attr_reader :pairs

    def initialize(pairs)
      super("Missing targets for: #{pairs.join(', ')}")
      @pairs = pairs
    end
  end
end
