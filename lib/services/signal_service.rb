require "json"

class SignalService
  MIN_POSITION_VALUE = 0.01
  MIN_TARGET_UPLIFT_PCT = 0.5
  MIN_RISK_REWARD = 4.0

  def initialize(grok_client:, config:, logger: nil)
    @grok = grok_client
    @config = config
    @logger = logger
  end

  def perform_market_exam(market_data)
    total_minutes = base_total_minutes
    market_data.each_with_object({}) do |(pair, info), acc|
      summary = market_exam_summary(pair, info)
      response = @grok.market_exam(pair: pair, payload: { summary: summary, total_minutes: total_minutes })
      acc[pair.to_s] = normalize_market_exam(response) if response
    end
  end

  def compute_target_zones(market_data, market_exam_results)
    total_minutes = base_total_minutes
    market_data.each_with_object({}) do |(pair, info), acc|
      pair_str = pair.to_s
      exam_summary = market_exam_results[pair_str]
      summary = target_zone_summary(pair, info, exam_summary)
      response = @grok.target_zones(pair: pair, payload: { summary: summary, total_minutes: total_minutes })
      next unless response

      target_data = normalize_target_zones(response)
      target_data[:bias] = determine_primary_bias(info)
      acc[pair_str] = target_data
    end
  end

  def fetch_signals(market_data, open_positions, target_zones:, performance_stats: {})
    total_minutes = base_total_minutes
    signals = {}

    @config.pairs.keys.each do |pair|
      pair_str = pair.to_s
      info = market_data[pair] || {}
      positions = significant_positions(open_positions[pair_str], info[:current_price])
      target_info = target_zones[pair_str]
      performance = performance_stats[pair_str]
      summary = signal_summary(pair, info, target_info, positions, performance)
      begin
        decision = @grok.trade_signal(pair: pair, payload: { summary: summary, total_minutes: total_minutes })
        processed = post_process_decision(pair, decision, info[:current_price], target_info)
        signals[pair] = processed || default_signal
      rescue GrokClient::MissingTargetsError
        signals[pair] = default_signal.merge(notes: "missing_target")
      end
    end

    signals
  end

  private

  def default_signal
    { action: "hold", target_price: nil, stop_price: nil, confidence: nil, notes: nil }
  end

  def base_total_minutes
    trade_settings = @config.trade_settings
    candle_count = trade_settings["candle_count"]
    interval = trade_settings["candle_interval"]
    interval_minutes = { "1min" => 1, "3min" => 3, "5min" => 5, "15min" => 15, "30min" => 30, "1hour" => 60 }[interval] || 1
    candle_count * interval_minutes
  end

  def market_exam_summary(pair, info)
    contexts = info[:contexts] || {}
    primary = base_snapshot_line(info)
    context_lines = contexts.map do |interval, ctx|
      format(
        "%s: trend %.2f%%, volatility %.2f%%, price %.6f",
        interval,
        safe_number(ctx[:trend]),
        safe_number(ctx[:volatility]),
        safe_number(ctx[:current_price])
      )
    end
    <<~TEXT
      Pair: #{pair}
      Primary: #{primary}
      Higher Timeframes:
      #{context_lines.join("\n")}
    TEXT
  end

  def target_zone_summary(pair, info, exam_summary)
    contexts = info[:contexts] || {}
    primary = base_snapshot_line(info)
    context_lines = contexts.map do |interval, ctx|
      format(
        "%s: trend %.2f%%, volatility %.2f%%, price %.6f",
        interval,
        safe_number(ctx[:trend]),
        safe_number(ctx[:volatility]),
        safe_number(ctx[:current_price])
      )
    end
    exam_line = if exam_summary
                  supports = Array(exam_summary[:support_levels]).map { |lvl| format('%.6f', safe_number(lvl)) }
                  resistances = Array(exam_summary[:resistance_levels]).map { |lvl| format('%.6f', safe_number(lvl)) }
                  "Exam bias: #{exam_summary[:bias]}, supports=[#{supports.join(', ')}], resistances=[#{resistances.join(', ')}]"
                else
                  "Exam bias: unknown"
                end
    candles = Array(info[:candles])
    recent_candles = candles.last(30)
    range_high = recent_candles.map { |c| safe_number(c[:high]) }.max
    range_low = recent_candles.map { |c| safe_number(c[:low]) }.min
    candle_lines = recent_candles.map do |candle|
      time = candle[:time].respond_to?(:utc) ? candle[:time].utc.strftime('%H:%M') : candle[:time].to_s
      format(
        "%s O%.4f H%.4f L%.4f C%.4f V%.2f",
        time,
        safe_number(candle[:open]),
        safe_number(candle[:high]),
        safe_number(candle[:low]),
        safe_number(candle[:close]),
        safe_number(candle[:volume])
      )
    end
    <<~TEXT
      Pair: #{pair}
      Primary: #{primary}
      #{exam_line}
      Higher Timeframes:
      #{context_lines.join("\n")}
      1m Range High: #{range_high ? format('%.6f', range_high) : 'n/a'}, Range Low: #{range_low ? format('%.6f', range_low) : 'n/a'}
      Recent 1m Candles (latest 30):
      #{candle_lines.join("\n")}
    TEXT
  end

  def signal_summary(pair, info, target_info, positions, performance)
    current_price = safe_number(info[:current_price])
    target_line = if target_info
                    supports = Array(target_info[:support_zones]).map { |z| format("%.6f@%.2f", safe_number(z[:level]), safe_number(z[:confidence])) }
                    resistances = Array(target_info[:resistance_zones]).map { |z| format("%.6f@%.2f", safe_number(z[:level]), safe_number(z[:confidence])) }
                    "Target zones => bias=#{target_info[:bias]}, supports=[#{supports.join(', ')}], resistances=[#{resistances.join(', ')}]"
                  else
                    "Target zones => unavailable"
                  end
    position_lines = Array(positions).map do |pos|
      timestamp = if pos[:time].respond_to?(:utc)
                    pos[:time].utc.iso8601
                  else
                    pos[:time].to_s
                  end
      format(
        "Holding %.6f units @ %.6f target %.6f stop %.6f since %s",
        safe_number(pos[:amount]),
        safe_number(pos[:entry_price]),
        safe_number(pos[:target_price]),
        safe_number(pos[:stop_price]),
        timestamp
      )
    end
    performance_line = formatted_performance(performance)

    <<~TEXT
      Pair: #{pair}
      Current price: #{format('%.6f', current_price)}
      Primary: #{base_snapshot_line(info)}
      #{target_line}
      Positions:
      #{position_lines.any? ? position_lines.join("\n") : "None"}
      Performance: #{performance_line}
    TEXT
  end

  def base_snapshot_line(info)
    format(
      "trend %.2f%%, volatility %.2f%%, price %.6f, volume Δ %.2f%%",
      safe_number(info[:trend]),
      safe_number(info[:volatility]),
      safe_number(info[:current_price]),
      safe_number(info[:volume_change])
    )
  end

  def determine_primary_bias(info)
    trend = safe_number(info[:trend])
    volatility = safe_number(info[:volatility])
    return "neutral" if trend.abs < 0.1 || volatility < 0.2
    trend.positive? ? "bullish" : "bearish"
  end

  def post_process_decision(pair, decision, current_price, target_info)
    return nil unless decision

    action = decision[:action]
    target_price = decision[:target_price]
    stop_price = decision[:stop_price]
    confidence = decision[:confidence]
    notes = decision[:notes]

    if action == "buy"
      current = safe_number(current_price)
      target = safe_number(target_price)
      if current <= 0 || target <= 0
        @logger&.warning("Dropping BUY for #{pair} due to missing price/target (price=#{current}, target=#{target})")
        return default_signal.merge(notes: "missing_price_or_target")
      end

      uplift_pct = ((target - current) / current * 100.0)

      if uplift_pct < MIN_TARGET_UPLIFT_PCT
        @logger&.info("Downgrading BUY for #{pair}: target uplift #{format('%.2f', uplift_pct)}% below #{MIN_TARGET_UPLIFT_PCT}% threshold")
        return default_signal.merge(notes: "target uplift #{format('%.2f', uplift_pct)}% < #{MIN_TARGET_UPLIFT_PCT}%")
      end

      stop = determine_stop_price(current, safe_number(stop_price), target_info)
      if stop.nil?
        @logger&.info("Downgrading BUY for #{pair}: unable to determine stop below support")
        return default_signal.merge(notes: "missing_stop")
      end

      risk = current - stop
      reward = target - current
      if risk <= 0 || reward <= 0
        @logger&.info("Downgrading BUY for #{pair}: invalid risk/reward (risk=#{risk}, reward=#{reward})")
        return default_signal.merge(notes: "invalid_risk_reward")
      end

      rr = reward / risk
      if rr < MIN_RISK_REWARD
        @logger&.info("Downgrading BUY for #{pair}: R/R #{format('%.2f', rr)} < #{MIN_RISK_REWARD}")
        return default_signal.merge(notes: "RR #{format('%.2f', rr)} < #{MIN_RISK_REWARD}")
      end

      annotated_notes = [notes, "uplift #{format('%.2f', uplift_pct)}%", "RR #{format('%.2f', rr)}"].compact.join(' | ')
      return {
        action: action,
        target_price: target_price,
        stop_price: stop,
        confidence: confidence,
        notes: annotated_notes
      }
    end

    decision[:stop_price] = safe_number(stop_price) if stop_price
    decision
  end

  def safe_number(value)
    value.respond_to?(:to_f) ? value.to_f : 0.0
  end

  def determine_stop_price(current_price, provided_stop, target_info)
    stop = provided_stop
    stop = nil if stop <= 0 || stop >= current_price

    unless stop
      supports = Array(target_info&.dig(:support_zones)).map do |zone|
        safe_number(zone.is_a?(Hash) ? zone[:level] : zone)
      end
      supports.reject!(&:zero?)
      candidate = supports.select { |lvl| lvl < current_price }.max
      candidate ||= supports.min
      if candidate && candidate.positive?
        stop = candidate * 0.999
      else
        stop = current_price * (1.0 - MIN_TARGET_UPLIFT_PCT / 100.0)
      end
    end

    return nil if stop <= 0 || stop >= current_price
    stop
  end

  def normalize_market_exam(response)
    return unless response.is_a?(Hash)

    {
      bias: response["bias"],
      support_levels: Array(response["support_levels"]).map { |s| s.to_f },
      resistance_levels: Array(response["resistance_levels"]).map { |r| r.to_f },
      volatility: response["volatility"],
      momentum: response["momentum"],
      notes: response["notes"]
    }
  end

  def normalize_target_zones(response)
    return unless response.is_a?(Hash)

    supports = Array(response["support_zones"]).map do |zone|
      { level: zone["level"].to_f, confidence: zone["confidence"].to_f }
    end
    resistances = Array(response["resistance_zones"]).map do |zone|
      { level: zone["level"].to_f, confidence: zone["confidence"].to_f }
    end
    {
      bias: response["bias"],
      support_zones: supports,
      resistance_zones: resistances,
      notes: response["notes"]
    }
  end

  def significant_positions(positions, current_price)
    return [] unless positions.is_a?(Array)

    positions.select do |pos|
      entry_price = pos[:entry_price] || current_price
      (pos[:amount].to_f * entry_price.to_f) >= MIN_POSITION_VALUE
    end
  end

  def formatted_performance(performance)
    return "{}" unless performance.is_a?(Hash) && performance.any?

    cleaned = performance.dup
    cleaned[:realized_pnl] = cleaned[:realized_pnl].to_f.round(6) if cleaned.key?(:realized_pnl)
    cleaned[:win_rate] = cleaned[:win_rate].to_f.round(2) if cleaned.key?(:win_rate) && !cleaned[:win_rate].nil?
    cleaned[:last_pnl] = cleaned[:last_pnl].to_f.round(6) if cleaned.key?(:last_pnl) && !cleaned[:last_pnl].nil?
    cleaned[:volume] = cleaned[:volume].to_f.round(6) if cleaned.key?(:volume)
    cleaned[:last_trade_at] = cleaned[:last_trade_at] if cleaned.key?(:last_trade_at)
    cleaned[:last_buy_at] = cleaned[:last_buy_at] if cleaned.key?(:last_buy_at)
    cleaned.to_json
  end
end
