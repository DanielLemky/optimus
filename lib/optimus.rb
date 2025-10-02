require "rufus-scheduler"
require "set"
require_relative "kucoin_client"
require_relative "grok_client"
require_relative "bot_logger"
require_relative "app_config"
require_relative "position_store"
require_relative "services/market_data_service"
require_relative "services/signal_service"
require_relative "services/trade_executor"
require_relative "discord_notifier"

class Optimus
  def initialize(config: AppConfig.new,
                 scheduler: Rufus::Scheduler.new,
                 kucoin_client: nil,
                 grok_client: nil,
                 logger: nil,
                 position_store: nil)
    @config = config
    @scheduler = scheduler
    @logger = logger || BotLogger.new
    @position_store = position_store || PositionStore.new(path: @config.positions_path, logger: @logger)
    @kucoin = kucoin_client || KucoinClient.new(logger: @logger)
    @discord_alert_notifier = DiscordNotifier.new(webhook_url: @config.discord_alert_webhook_url, logger: @logger)
    @grok = grok_client || GrokClient.new(config: @config, logger: @logger, alert_notifier: @discord_alert_notifier)
    @market_data_service = MarketDataService.new(kucoin: @kucoin, config: @config, logger: @logger)
    @signal_service = SignalService.new(grok_client: @grok, config: @config, logger: @logger)
    @discord_notifier = DiscordNotifier.new(webhook_url: @config.discord_webhook_url, logger: @logger)
    @discord_trade_notifier = DiscordNotifier.new(webhook_url: @config.discord_trade_webhook_url, logger: @logger)
    @discord_signal_notifier = DiscordNotifier.new(webhook_url: @config.discord_signal_webhook_url, logger: @logger)
    @trade_executor = TradeExecutor.new(kucoin: @kucoin, config: @config, logger: @logger, trade_notifier: @discord_trade_notifier)
    @dust_notified = Set.new

    @open_positions = @position_store.load(@config.pairs.keys)
    @market_exam_results = {}
    @target_zones = {}

    @logger.positions("Loaded positions: #{summarize_positions(@open_positions)}")
    sync_positions_with_kucoin(true)
    @logger.positions("Initial positions after sync: #{summarize_positions(@open_positions)}")
    log_account_value
    perform_initial_analysis
  end

  def start
    puts "Optimus has started"
    frequency = @config.trade_settings.fetch("frequency")
    @logger.info("Starting with trade frequency: #{frequency}s")
    @scheduler.every "#{frequency}s", first_in: "0s" do
      analyze_all_pairs
    end
    @scheduler.join
  end

  private

  def analyze_all_pairs
    @logger.positions("Current open positions: #{summarize_positions(@open_positions)}")
    market_data = @market_data_service.fetch_all
    update_target_zones(market_data)
    signals = generate_signals(market_data)
    log_signal_summary(signals, market_data)
    execute_signals(signals, market_data)
    sync_positions_with_kucoin
    log_account_value
    log_cycle_summary
  end

  def perform_initial_analysis
    primary_data = @market_data_service.fetch_all
    high_tf_data = @market_data_service.fetch_interval(@config.market_exam_interval, @config.market_exam_candle_count, include_candles: true)
    @market_exam_results = @signal_service.perform_market_exam(high_tf_data) || {}
    log_market_exam_results(@market_exam_results)
    update_target_zones(primary_data)
    signals = generate_signals(primary_data)
    log_signal_summary(signals, primary_data, prefix: "Initial signals")
    execute_signals(signals, primary_data)
  rescue StandardError => e
    @logger&.error("Initial analysis failed: #{e.message}")
  end

  def update_target_zones(market_data)
    @target_zones = @signal_service.compute_target_zones(market_data, @market_exam_results) || {}
    log_target_zones(@target_zones)
  rescue StandardError => e
    @logger&.error("Failed to update target zones: #{e.message}")
    @target_zones ||= {}
  end

  def generate_signals(market_data)
    performance_stats = @trade_executor.performance_snapshot
    @signal_service.fetch_signals(
      market_data,
      @open_positions,
      target_zones: @target_zones,
      performance_stats: performance_stats
    )
  rescue StandardError => e
    @logger&.error("Failed to generate signals: #{e.message}")
    hold_all_pairs
  end

  def execute_signals(signals, market_data)
    balances = @trade_executor.account_balances
    usdt_balance = @trade_executor.usdt_balance_from(balances)
    trade_amount = @config.trade_amount_usdt
    @logger.info("USDT balance before trades: #{usdt_balance}")
    if usdt_balance < trade_amount
      @logger.warning("Insufficient USDT balance: #{usdt_balance} < #{trade_amount} - Skipping new buys")
      signals = signals.transform_values do |data|
        next data unless data[:action] == "buy"

        data.merge(action: "hold", target_price: nil, stop_price: nil, notes: [data[:notes], "blocked (low USDT)"].compact.join(' | '))
      end
    end
    positions_updated = @trade_executor.execute(signals, market_data, @open_positions, balances: balances)
    if positions_updated
      persist_positions
      @logger.positions("Updated positions: #{summarize_positions(@open_positions)}")
    end
    adjust_trailing_stops(market_data)
  end

  def hold_all_pairs
    @config.pairs.keys.each_with_object({}) do |pair, acc|
      acc[pair] = { action: "hold", target_price: nil, confidence: nil, notes: nil }
    end
  end

  def log_market_exam_results(results)
    return if results.nil? || results.empty?

    summary = results.map do |pair, data|
      supports = Array(data[:support_levels]).map { |lvl| format('%.4f', lvl) }.join('/')
      resistances = Array(data[:resistance_levels]).map { |lvl| format('%.4f', lvl) }.join('/')
      "#{pair}: bias=#{data[:bias]} S=[#{supports}] R=[#{resistances}]"
    end
    message = "Market exam → #{summary.join(' | ')}"
    @logger.signals(message)
    bias_counts = results.each_with_object(Hash.new(0)) do |(_pair, data), acc|
      acc[data[:bias]] += 1 if data[:bias]
    end
    bias_summary = bias_counts.map { |bias, count| "#{bias}=#{count}" }.join(', ')
    bias_summary = 'no bias data' if bias_summary.empty?
    @logger.info("Market exam: #{bias_summary}")
  end

  def log_target_zones(zones)
    return if zones.nil? || zones.empty?

    summary = zones.map do |pair, data|
      supports = Array(data[:support_zones]).map { |z| format('%.4f@%.2f', z[:level], z[:confidence]) }.join('/')
      resistances = Array(data[:resistance_zones]).map { |z| format('%.4f@%.2f', z[:level], z[:confidence]) }.join('/')
      "#{pair}: bias=#{data[:bias]} S=[#{supports}] R=[#{resistances}]"
    end
    message = "Target zones → #{summary.join(' | ')}"
    @logger.signals(message)
    @logger.info("Target zones refreshed for #{zones.length} pairs")
  end

  def log_signal_summary(signals, market_data, prefix: "Signals")
    return if signals.nil? || signals.empty?

    summary = signals.map do |pair, data|
      action = data[:action]
      target = data[:target_price] ? format('%.4f', data[:target_price]) : "-"
      stop = data[:stop_price] ? format('%.4f', data[:stop_price]) : "-"
      confidence = data[:confidence] ? format('%.2f', data[:confidence]) : "-"
      note = data[:notes]&.to_s&.strip
      note_clause = note&.empty? ? "" : " reason='#{note}'"
      "#{pair}: #{action.upcase} tgt=#{target} stop=#{stop} conf=#{confidence}#{note_clause}"
    end
    message = "#{prefix} → #{summary.join(' | ')}"
    @logger.signals(message)
    action_counts = signals.each_with_object(Hash.new(0)) do |(_pair, data), acc|
      acc[data[:action]&.downcase || 'unknown'] += 1
    end
    confidences = signals.values.map { |data| data[:confidence] }.compact
    avg_conf = confidences.any? ? format('%.2f', confidences.sum / confidences.size) : "-"
    counts_summary = action_counts.map { |action, count| "#{action.upcase}=#{count}" }.join(', ')
    @logger.info("#{prefix}: #{counts_summary} (avg conf #{avg_conf})")

    reason_snippets = signals.map do |pair, data|
      note = data[:notes]&.to_s&.strip
      next if note.nil? || note.empty?
      "#{pair}: #{note}"
    end.compact

    if reason_snippets.any?
      formatted_reasons = reason_snippets.map { |line| "  #{line}" }.join("\n")
      @logger.info("Signal reasons:\n#{formatted_reasons}")
    end

    if @discord_signal_notifier&.enabled?
      timestamp = friendly_timestamp
      blocks = build_position_blocks(market_data)

      message = if blocks.empty?
                  [timestamp, "**Current Positions**", "None"].join("\n\n")
                else
                  [timestamp, "**Current Positions**", blocks.join("\n\n")].join("\n\n")
                end

      @discord_signal_notifier.notify(message)
    end
  end

  def sync_positions_with_kucoin(startup = false)
    balances = @kucoin.get_account_balances("trade")
    actual_positions = Hash[@config.pairs.keys.map { |pair| [pair.to_s, []] }]
    trade_settings = @config.trade_settings

    balances.each do |account|
      currency = account[:currency]
      available = account[:available].to_f
      pair = "#{currency}-USDT"
      next unless @config.pairs.key?(pair)

      unless available.positive?
        @dust_notified.delete(pair)
        next
      end

      candles = @kucoin.get_candles(pair, trade_settings["candle_interval"], 1)
      current_price = candles&.first&.dig(:close) || 0.0
      timestamp = candles&.first&.dig(:time)
      position_value = available * current_price
      rules = @kucoin.symbol_rule_for(pair)
      min_size = rules["min_size"].to_f

      if available < min_size
        handle_dust_position(pair, available, current_price, min_size, position_value)
        actual_positions[pair.to_s] = []
        next
      else
        @dust_notified.delete(pair)
      end

      if position_value >= 0.01
        pair_str = pair.to_s
        if startup || @open_positions[pair_str].empty?
          actual_positions[pair_str] << synced_position_snapshot(current_price, available, timestamp)
        else
          actual_positions[pair_str] = @open_positions[pair_str].map do |pos|
            pos[:amount] = available if pos[:amount] > available
            pos[:entry_price] ||= current_price
            pos[:time] ||= timestamp || Time.now
            pos
          end
        end
      else
        unless @dust_notified.include?(pair)
          @logger.info("Ignoring #{pair} position during sync: #{available} at #{current_price} (#{position_value}) < $0.01 threshold")
          @dust_notified.add(pair)
        end
      end
    end

    @config.pairs.keys.each do |pair|
      pair_str = pair.to_s
      log_positions = @open_positions[pair_str]&.map { |p| p[:amount] }&.sum || 0
      actual = actual_positions[pair_str].map { |p| p[:amount] }.sum
      min_size = @kucoin.symbol_rule_for(pair_str)["min_size"]
      if log_positions != actual
        if actual.positive? && actual < min_size
          handle_dust_position(pair_str, actual, @open_positions[pair_str]&.first&.dig(:entry_price) || 0.0, min_size, actual * (@open_positions[pair_str]&.first&.dig(:entry_price) || 0.0))
          actual_positions[pair_str] = []
        else
          @logger.warning("Position mismatch for #{pair_str}: Optimus=#{log_positions}, KuCoin=#{actual}, min_size=#{min_size}")
          if startup || actual.positive?
            @logger.info("Syncing position for #{pair_str}: Setting to #{actual}")
            @open_positions[pair_str] = actual_positions[pair_str]
          elsif log_positions > actual
            @open_positions[pair_str].clear
          end
        end
      else
        @dust_notified.delete(pair_str)
      end
    end

    persist_positions
    @logger.positions("Post-sync positions: #{summarize_positions(@open_positions)}")
  end

  def fetch_account_value
    balances = @kucoin.get_account_balances("trade")
    trade_settings = @config.trade_settings
    snapshot = {
      total: 0.0,
      totals: { available: 0.0, holds: 0.0 },
      breakdown: []
    }
    price_cache = {}

    balances.each do |account|
      currency = account[:currency]
      available = account[:available].to_f
      holds = account[:holds].to_f
      next if available.zero? && holds.zero?

      pair_label = currency == "USDT" ? "USDT" : "#{currency}-USDT"
      price_usdt = if currency == "USDT"
                     1.0
                   else
                     price_cache[pair_label] ||= begin
                       candles = @kucoin.get_candles(pair_label, trade_settings["candle_interval"], 1)
                       candles&.first&.dig(:close)&.to_f || 0.0
                     rescue StandardError => e
                       @logger.warning("Unable to fetch price for #{pair_label} during account value snapshot: #{e.message}")
                       0.0
                     end
                   end

      available_usdt = available * price_usdt
      holds_usdt = holds * price_usdt
      total_usdt = available_usdt + holds_usdt

      snapshot[:totals][:available] += available_usdt
      snapshot[:totals][:holds] += holds_usdt
      snapshot[:total] += total_usdt
      snapshot[:breakdown] << { currency: currency, available_usdt: available_usdt, holds_usdt: holds_usdt }
    end

    snapshot
  end

  def log_account_value
    snapshot = fetch_account_value
    total = snapshot[:total].round(4)
    total_available = snapshot[:totals][:available].round(4)
    total_holds = snapshot[:totals][:holds].round(4)

    message = "Total=#{format('%.4f', total)} USDT | Available=#{format('%.4f', total_available)} USDT | Holds=#{format('%.4f', total_holds)} USDT"

    @logger.account_value(message)
    if @discord_notifier&.enabled?
      friendly_lines = [
        friendly_timestamp,
        "**Account Value Snapshot**",
        "Total: #{format('%.4f', total)} USDT",
        "Available: #{format('%.4f', total_available)} USDT",
        "Holds: #{format('%.4f', total_holds)} USDT"
      ]
      @discord_notifier.notify(friendly_lines.join("\n"))
    end
    snapshot
  end

  def persist_positions
    @position_store.save(@open_positions)
  end

  def summarize_positions(positions_hash)
    blocks = []
    positions_hash.each do |pair, positions|
      next unless positions.is_a?(Array) && positions.any?
      positions.each do |pos|
        blocks << position_log_block(pair, pos, nil)
      end
    end

    return "none" if blocks.empty?

    blocks.join("\n")
  end

  def average_entry_price(positions)
    total_amount = positions.sum { |pos| pos[:amount].to_f }
    return 0 if total_amount.zero?

    weighted_sum = positions.sum do |pos|
      pos[:amount].to_f * (pos[:entry_price] || 0).to_f
    end
    weighted_sum / total_amount
  end

  def build_position_blocks(market_data)
    @open_positions.each_with_object([]) do |(pair, positions), acc|
      next unless positions.is_a?(Array) && positions.any?
      current_price = market_data[pair]&.dig(:current_price)

      positions.each do |pos|
        pnl = if current_price && pos[:entry_price]
                (current_price - pos[:entry_price].to_f) * pos[:amount].to_f
              end

        acc << position_log_block(pair, pos.merge(current_price: current_price, current_pnl: pnl), current_price)
      end
    end
  end

  def position_log_block(pair, position, current_price_override)
    current = current_price_override || position[:current_price]
    entry = position[:entry_price]
    target = position[:target_price]
    stop = position[:stop_price]
    amount = position[:amount]
    pnl = position[:current_pnl]

    [
      "#{pair}",
      "  current: #{format_decimal(current, 4)}",
      "  entry: #{format_decimal(entry, 4)}",
      "  target: #{format_decimal(target, 4)}",
      "  stop: #{format_decimal(stop, 4)}",
      "  amount: #{format_decimal(amount, 4)}",
      "  P&L: #{format_decimal(pnl, 4)} USDT"
    ].join("\n")
  end

  def log_cycle_summary
    balances_snapshot = fetch_account_value
    total_positions = @open_positions.sum { |_pair, positions| Array(positions).count { |pos| pos[:amount].to_f.positive? } }
    @logger.info("Cycle complete ☑️ Total=#{format('%.4f', balances_snapshot[:total])} USDT | Positions=#{total_positions}")
  end

  def handle_dust_position(pair, amount, current_price, min_size, position_value = nil)
    pair_str = pair.to_s
    @open_positions[pair_str] = []

    return if @dust_notified.include?(pair)

    price = current_price.to_f
    value = position_value || (price * amount.to_f)
    message = "Clearing #{pair} dust below min_size #{min_size}: amount=#{amount}, value≈#{format('%.6f', value)}"
    @logger.info(message)
    @dust_notified.add(pair)
  end

  def synced_position_snapshot(current_price, amount, timestamp)
    {
      entry_price: current_price,
      amount: amount,
      target_price: nil,
      stop_price: nil,
      time: timestamp || Time.now
    }
  end

  def friendly_timestamp
    Time.now.utc.strftime('%H:%M • %d %b %Y UTC')
  end

  def format_decimal(value, decimals)
    return 'n/a' if value.nil?
    format("%.#{decimals}f", value.to_f)
  end

  def adjust_trailing_stops(market_data)
    @open_positions.each do |pair, positions|
      info = market_data[pair]
      next unless info
      current_price = info[:current_price].to_f
      next unless current_price.positive?

      positions.each do |pos|
        entry = pos[:entry_price].to_f
        target = pos[:target_price].to_f
        next if entry.zero? || target.zero?

        halfway = entry + (target - entry) * 0.5
        next unless current_price >= halfway

        if pos[:stop_price].nil? || pos[:stop_price] < entry
          pos[:stop_price] = entry
          pos[:notes] = [pos[:notes], 'stop moved to entry'].compact.join(' | ')
          @logger&.info("Trailing stop adjusted to entry for #{pair} at #{entry}")
        end
      end
    end
  end
end
