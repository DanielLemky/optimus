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
    @grok = grok_client || GrokClient.new(config: @config, logger: @logger)
    @market_data_service = MarketDataService.new(kucoin: @kucoin, config: @config, logger: @logger)
    @signal_service = SignalService.new(grok_client: @grok, config: @config, logger: @logger)
    @trade_executor = TradeExecutor.new(kucoin: @kucoin, config: @config, logger: @logger)
    @dust_notified = Set.new

    @open_positions = @position_store.load(@config.pairs.keys)
    @logger.positions("Loaded positions: #{summarize_positions(@open_positions)}")
    sync_positions_with_kucoin(true)
    @logger.positions("Initial positions after sync: #{summarize_positions(@open_positions)}")
    log_account_value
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
    signals = @signal_service.fetch_signals(market_data, @open_positions)
    @logger.signals("Signals received: #{signals.inspect}")
    balances = @trade_executor.account_balances
    usdt_balance = @trade_executor.usdt_balance_from(balances)
    trade_amount = @config.trade_amount_usdt
    @logger.info("USDT balance before trades: #{usdt_balance}")
    if usdt_balance < trade_amount
      @logger.warning("Insufficient USDT balance: #{usdt_balance} < #{trade_amount} - Skipping trades")
      return
    end
    positions_updated = @trade_executor.execute(signals, market_data, @open_positions, balances: balances)
    if positions_updated
      persist_positions
      @logger.positions("Updated positions: #{summarize_positions(@open_positions)}")
    end
    sync_positions_with_kucoin
    log_account_value
    log_cycle_summary
  end

  def sync_positions_with_kucoin(startup = false)
    balances = @kucoin.get_account_balances("trade")
    actual_positions = Hash[@config.pairs.keys.map { |pair| [pair.to_s, []] }]
    trade_settings = @config.trade_settings
    
    balances.each do |account|
      currency = account[:currency]
      available = account[:available].to_f
      pair = "#{currency}-USDT"
      next unless @config.pairs.key?(pair) && available > 0

      candles = @kucoin.get_candles(pair, trade_settings["candle_interval"], 1)
      current_price = candles&.first&.dig(:close) || 0.0
      timestamp = candles&.first&.dig(:time)
      position_value = available * current_price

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
      pair = pair.to_s
      log_positions = @open_positions[pair]&.map { |p| p[:amount] }&.sum || 0
      actual = actual_positions[pair].map { |p| p[:amount] }.sum
      min_size = @kucoin.symbol_rule_for(pair)["min_size"]
      if log_positions != actual
        if actual > 0 && actual < min_size
          @logger.info("Clearing #{pair} dust position below min_size #{min_size}: #{actual}")
          @open_positions[pair] = []
        else
          @logger.warning("Position mismatch for #{pair}: Optimus=#{log_positions}, KuCoin=#{actual}, min_size=#{min_size}")
          if startup || actual.positive?
            @logger.info("Syncing position for #{pair}: Setting to #{actual}")
            @open_positions[pair] = actual_positions[pair]
          elsif log_positions > actual
            @open_positions[pair].clear
          end
        end
      else
        @dust_notified.delete(pair) if @dust_notified.include?(pair)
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
    snapshot
  end

  def persist_positions
    @position_store.save(@open_positions)
  end

  def summarize_positions(positions_hash)
    summary = positions_hash.each_with_object([]) do |(pair, positions), acc|
      next unless positions.is_a?(Array) && positions.any?

      total_amount = positions.sum { |pos| pos[:amount].to_f }
      avg_entry = average_entry_price(positions)
      target = positions.first[:target_price]
      target_str = target ? " target #{format('%.4f', target)}" : ""
      acc << "#{pair}: #{format('%.6f', total_amount)} @ #{format('%.4f', avg_entry)}#{target_str}"
    end

    summary.empty? ? "none" : summary.join(" | ")
  end

  def average_entry_price(positions)
    total_amount = positions.sum { |pos| pos[:amount].to_f }
    return 0 if total_amount.zero?

    weighted_sum = positions.sum do |pos|
      pos[:amount].to_f * (pos[:entry_price] || 0).to_f
    end
    weighted_sum / total_amount
  end

  def log_cycle_summary
    balances_snapshot = fetch_account_value
    total_positions = @open_positions.sum { |_pair, positions| Array(positions).count { |pos| pos[:amount].to_f.positive? } }
    @logger.info("Cycle complete ☑️ Total=#{format('%.4f', balances_snapshot[:total])} USDT | Positions=#{total_positions}")
  end

  def synced_position_snapshot(current_price, amount, timestamp)
    {
      entry_price: current_price,
      amount: amount,
      target_price: nil,
      time: timestamp || Time.now
    }
  end
end
