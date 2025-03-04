require "httparty"

class GrokClient
  BASE_URL = "https://api.x.ai/v1/"

  def initialize
    @api_key = ENV["GROK_API_KEY"]
    @config = YAML.load_file("config/config.yml")
    raise "Missing Grok API key" unless @api_key
  end

  def analyze_market(data)
    prompt = build_prompt(data)
    body = {
      model: "grok-2-1212",
      messages: [{ role: "user", content: prompt }],
      max_tokens: 150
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
  rescue StandardError => e
    puts "Grok API failed: #{e.message}"
    log_decision(prompt, { error: e.message }, data.keys.map { |pair| [pair, "hold"] }.to_h) if prompt
    data.keys.map { |pair| [pair, "hold"] }.to_h
  end

  private

  def build_prompt(data)
    candle_count = @config["trade_settings"]["candle_count"]
    interval = @config["trade_settings"]["candle_interval"]
    interval_minutes = {"1min" => 1, "5min" => 5, "15min" => 15, "30min" => 30, "1hour" => 60}[interval] || 1
    total_minutes = candle_count * interval_minutes

    data_str = data.map do |pair, info|
      trend = info[:trend]
      current_price = info[:current_price]
      volume_change = info[:volume_change]
      positions = info[:positions]
      position_str = if positions
        "\nPositions:\n" + positions.map do |p|
          entry_price = p[:entry_price] || current_price
          "Bought #{p[:amount]} #{pair} at #{entry_price} on #{p[:entry_time]}"
        end.join("\n")
      else
        ""
      end
      "#{pair}: Trend (last #{total_minutes} min): #{trend}%, Volume Change: #{volume_change}%, Current Price: #{current_price}#{position_str}"
    end.join("\n")

    @config["grok_settings"]["prompt"]
      .sub("%{data_str}", data_str)
      .sub("%{total_minutes}", total_minutes.to_s)
      .sub("%{candle_count}", candle_count.to_s)
  end


  def parse_response(response, pairs)
    content = response["choices"]&.first&.dig("message", "content")&.strip || ""
    signals = {}
    content.split(",").each do |pair_signal|
      pair, signal = pair_signal.split(":").map(&:strip)
      signals[pair] = signal&.downcase if pair && signal && pairs.include?(pair)
    end
    pairs.each { |pair| signals[pair] ||= "hold" }
    signals
  end

  def log_decision(prompt, response, signals)
    timestamp = Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
    log_entry = <<~LOG
      [#{timestamp}]
      Prompt: #{prompt}
      Signals: #{signals.to_json}
      ---
    LOG
    File.open("logs/grok_decisions.log", "a") { |f| f.puts log_entry }
  end
end

def build_prompt(data)
  candle_count = @config["trade_settings"]["candle_count"]
  interval = @config["trade_settings"]["candle_interval"]
  interval_minutes = {"1min" => 1, "5min" => 5, "15min" => 15, "30min" => 30, "1hour" => 60}[interval] || 1
  total_minutes = candle_count * interval_minutes

  data_str = data.map do |pair, info|
    trend = info[:trend]
    current_price = info[:current_price]
    volume_change = info[:volume_change]
    positions = info[:positions]
    position_str = if positions
      "\nPositions:\n" + positions.map do |p|
        entry_price = p[:entry_price] || current_price
        "Bought #{p[:amount]} #{pair} at #{entry_price} on #{p[:entry_time]}"
      end.join("\n")
    else
      ""
    end
    "#{pair}: Trend (last #{total_minutes} min): #{trend}%, Volume Change: #{volume_change}%, Current Price: #{current_price}#{position_str}"
  end.join("\n")

  @config["grok_settings"]["prompt"]
    .sub("%{data_str}", data_str)
    .sub("%{total_minutes}", total_minutes.to_s)
    .sub("%{candle_count}", candle_count.to_s)
end
