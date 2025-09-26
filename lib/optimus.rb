require "rufus-scheduler"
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
    @signal_service = SignalService.new(grok_client: @grok, config: @config)
    @trade_executor = TradeExecutor.new(kucoin: @kucoin, config: @config, logger: @logger)

    @open_positions = @position_store.load(@config.pairs.keys)
    @logger.positions("Positions from store: #{@open_positions.inspect}")
    sync_positions_with_kucoin(true)
    @logger.positions("Initial positions after sync: #{@open_positions.inspect}")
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
    @logger.positions("Current open positions: #{@open_positions.inspect}")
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
      @logger.positions("Updated positions: #{@open_positions.inspect}")
    end
    sync_positions_with_kucoin
    log_account_value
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
      position_value = available * current_price
      
      if position_value >= 0.01
        pair_str = pair.to_s
        if startup || @open_positions[pair_str].empty?
          actual_positions[pair_str] << { entry_price: nil, amount: available, time: Time.now }
        else
          actual_positions[pair_str] = @open_positions[pair_str].map do |pos|
            pos[:amount] = available if pos[:amount] > available
            pos
          end
        end
      end
    end

    @config.pairs.keys.each do |pair|
      pair = pair.to_s
      log_positions = @open_positions[pair]&.map { |p| p[:amount] }&.sum || 0
      actual = actual_positions[pair].map { |p| p[:amount] }.sum
      min_size = @kucoin.symbol_rule_for(pair)["min_size"]
      if log_positions != actual
        @logger.warning("Position mismatch for #{pair}: Optimus=#{log_positions}, KuCoin=#{actual}, min_size=#{min_size}")
        if startup || (actual > 0 && actual < min_size)
          @logger.info("Syncing position for #{pair}: Setting to #{actual > 0 && actual < min_size ? 0 : actual}")
          @open_positions[pair] = actual > 0 && actual < min_size ? [] : actual_positions[pair]
        elsif log_positions > actual
          @open_positions[pair].clear
        end
      end
    end
    persist_positions
  end

  def fetch_account_value
    balances = @kucoin.get_account_balances("trade")
    trade_settings = @config.trade_settings
    snapshot = {
      total: 0.0,
      totals: { available: 0.0, holds: 0.0 }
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
  end

  def persist_positions
    @position_store.save(@open_positions)
  end
end
