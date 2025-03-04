require "rufus-scheduler"
require "yaml"
require "json"
require_relative "kucoin_client"
require_relative "grok_client"
require_relative "logger"

class Optimus
  def initialize
    @config = YAML.load_file("config/config.yml")
    @scheduler = Rufus::Scheduler.new
    @kucoin = KucoinClient.new
    @grok = GrokClient.new
    @logger = Logger.new
    # Initialize all pairs with empty arrays
    @open_positions = Hash[@config["pairs"].keys.map { |pair| [pair.to_s, []] }]
    # Load from file or merge, then sync with KuCoin
    loaded_positions = load_positions_from_file || {}
    @open_positions.merge!(loaded_positions)
    @logger.positions("Positions from file: #{@open_positions.inspect}")
    sync_positions_with_kucoin(true)  # Force KuCoin sync at startup
    @logger.positions("Initial positions after sync: #{@open_positions.inspect}")
    log_account_value
  end

  def start
    puts "Optimus has started"
    @logger.info("Starting with trade frequency: #{@config['trade_settings']['frequency']}s")
    @scheduler.every "#{@config['trade_settings']['frequency']}s", first_in: "0s" do
      analyze_all_pairs
    end
    @scheduler.join
  end

  private

  def analyze_all_pairs
    @logger.positions("Current open positions: #{@open_positions.inspect}")
    market_data = fetch_market_data
    signals = fetch_trading_signals(market_data)
    @logger.signals("Signals received: #{signals.inspect}")
    execute_trades(signals, market_data)
    sync_positions_with_kucoin  # Sync after trades
    log_account_value
  end

  def fetch_market_data
    pair_data = {}
    @config["pairs"].keys.each do |pair|
      @open_positions[pair.to_s] ||= []  # Ensure pair exists
      pair_data[pair] = fetch_pair_data(pair)
    end
    pair_data
  end

  def fetch_pair_data(pair)
    begin
      candles = @kucoin.get_candles(pair, @config["trade_settings"]["candle_interval"], @config["trade_settings"]["candle_count"])
      if candles.nil? || candles.empty?
        @logger.warning("No candle data for #{pair} - skipping")
        return { trend: 0.0, volatility: 0.0, current_price: 0.0, volume_change: 0.0, candles: nil }
      end
      analyze_candles(candles)
    rescue StandardError => e
      @logger.error("Failed to fetch candles for #{pair}: #{e.message}")
      { trend: 0.0, volatility: 0.0, current_price: 0.0, volume_change: 0.0, candles: nil }
    end
  end

  def analyze_candles(candles)
    prices = candles.map { |c| c[:close] }
    volumes = candles.map { |c| c[:volume] }
    volume_change = volumes.first.zero? ? 0.0 : ((volumes.last - volumes.first) / volumes.first * 100).round(2)
    {
      trend: ((prices.last - prices.first) / prices.first * 100).round(2),
      volatility: ((prices.max - prices.min) / prices.min * 100).round(2),
      current_price: prices.last,
      volume_change: volume_change,
      candles: candles
    }
  end

  def fetch_trading_signals(market_data)
    data = build_grok_input(market_data)
    @grok.analyze_market(data)
  end

  def build_grok_input(market_data)
    data = {}
    @config["pairs"].keys.each do |pair|
      pair_str = pair.to_s
      data[pair] = market_data[pair].slice(:trend, :volatility, :current_price, :volume_change) || { trend: 0.0, volatility: 0.0, current_price: 0.0, volume_change: 0.0 }
      data[pair][:candles] = market_data[pair][:candles]
      if @open_positions[pair_str].any?
        significant_positions = filter_significant_positions(pair_str, market_data[pair][:current_price])
        data[pair][:positions] = significant_positions.map do |pos|
          { entry_price: pos[:entry_price], amount: pos[:amount], entry_time: pos[:time].utc.strftime("%Y-%m-%d %H:%M:%S") }
        end if significant_positions.any?
      end
    end
    data
  end

  def filter_significant_positions(pair, current_price)
    @open_positions[pair].select do |pos|
      position_value = pos[:amount] * (pos[:entry_price] || current_price)
      position_value >= 0.01
    end
  end

  def execute_trades(signals, market_data)
    @config["pairs"].keys.each do |pair|
      current_price = market_data[pair][:current_price]
      candles = market_data[pair][:candles]

      execute_buy(pair, signals[pair], current_price, candles) if should_buy?(pair, signals[pair])
      execute_sell(pair, signals[pair], current_price) if should_sell?(pair, signals[pair], current_price)
    end
  end

  def should_buy?(pair, signal)
    signal == "buy" && @open_positions[pair.to_s].length < 3
  end

  def execute_buy(pair, signal, current_price, candles)
    usdt_amount = @config["trade_amount_usdt"] || 5
    amount = (usdt_amount / current_price).round(8)
    @kucoin.place_order(pair, "buy", amount)
    @open_positions[pair.to_s] << { entry_price: current_price, amount: amount, time: Time.now }
    @logger.trade("BOUGHT -- #{amount} #{pair} at #{current_price}")
    @logger.info("Bought #{amount} #{pair} at #{current_price}")
    save_positions
    @logger.positions("Updated positions after buy: #{@open_positions.inspect}")
  end

  def should_sell?(pair, signal, current_price)
    pair_str = pair.to_s
    return false unless @open_positions[pair_str].any?
    total_amount = @open_positions[pair_str].sum { |pos| pos[:amount] }
    return false if total_amount <= 0

    avg_entry = @open_positions[pair_str].sum { |pos| pos[:entry_price] || current_price } / @open_positions[pair_str].length
    profit_percent = ((current_price - avg_entry) / avg_entry * 100).round(2)
    age_hours = (Time.now - @open_positions[pair_str].first[:time]) / 3600
    stop_loss = age_hours < 24 ? @config['risk']['stop_loss_short'].to_f : @config['risk']['stop_loss_long'].to_f
    profit_target = @config['risk']['profit_target'].to_f

    signal == "sell" || profit_percent >= profit_target || profit_percent <= stop_loss
  end

  def execute_sell(pair, signal, current_price)
    pair_str = pair.to_s
    total_amount = @open_positions[pair_str].sum { |pos| pos[:amount] }
    @kucoin.place_order(pair, "sell", total_amount)
    total_pnl = @open_positions[pair_str].sum { |pos| calculate_pnl(pair_str, current_price, pos) }
    @logger.trade("SOLD -- #{total_amount} #{pair} at #{current_price} -- P&L: #{total_pnl}")
    @logger.info("Sold #{total_amount} #{pair} at #{current_price}, P&L: #{total_pnl}")
    @open_positions[pair_str].clear
    save_positions
    @logger.positions("Updated positions after full sell: #{@open_positions.inspect}")
  end

  def sync_positions_with_kucoin(startup = false)
    balances = @kucoin.get_account_balances("trade")
    actual_positions = Hash[@config["pairs"].keys.map { |pair| [pair.to_s, []] }]
    
    balances.each do |account|
      currency = account[:currency]
      available = account[:available].to_f
      pair = "#{currency}-USDT"
      next unless @config["pairs"].key?(pair) && available > 0

      candles = @kucoin.get_candles(pair, @config["trade_settings"]["candle_interval"], 1)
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

    @config["pairs"].keys.each do |pair|
      pair = pair.to_s
      log_positions = @open_positions[pair]&.map { |p| p[:amount] }&.sum || 0
      actual = actual_positions[pair].map { |p| p[:amount] }.sum
      if log_positions != actual
        @logger.warning("Position mismatch for #{pair}: Optimus=#{log_positions}, KuCoin=#{actual}")
        if startup
          @open_positions[pair] = actual_positions[pair]  # Force KuCoin truth at start
        elsif log_positions > actual
          @open_positions[pair].clear  # Trade likely failed—clear excess
        end
      end
    end
    save_positions
  end

  def calculate_pnl(pair, current_price, position)
    entry_price = position[:entry_price] || current_price
    ((current_price - entry_price) * position[:amount]).round(6)
  end

  def fetch_account_value
    balances = @kucoin.get_account_balances("trade")
    total_usdt = 0.0

    balances.each do |account|
      currency = account[:currency]
      available = account[:available].to_f
      total_usdt += available if currency == "USDT"
      next unless @config["pairs"].key?("#{currency}-USDT")

      pair = "#{currency}-USDT"
      candles = @kucoin.get_candles(pair, @config["trade_settings"]["candle_interval"], 1)
      current_price = candles&.first&.dig(:close) || 0.0
      total_usdt += available * current_price
    end
    total_usdt
  end

  def log_account_value
    total_value = fetch_account_value
    @logger.account_value(total_value.round(4))
  end

  def save_positions
    File.write("positions.json", JSON.dump(@open_positions.transform_values do |positions|
      positions.map { |p| { entry_price: p[:entry_price], amount: p[:amount], time: p[:time].to_s } }
    end))
  end

  def load_positions_from_file
    return nil unless File.exist?("positions.json")
    begin
      json_data = JSON.parse(File.read("positions.json"), symbolize_names: true)
      json_data.transform_values do |positions|
        positions.map do |pos|
          {
            entry_price: pos[:entry_price]&.to_f,
            amount: pos[:amount].to_f,
            time: Time.parse(pos[:time])
          }
        end
      end
    rescue JSON::ParserError, TypeError, ArgumentError => e
      @logger.error("Failed to load positions.json: #{e.message} - Falling back to KuCoin")
      nil
    end
  end

  def load_positions_from_kucoin
    positions = Hash[@config["pairs"].keys.map { |pair| [pair.to_s, []] }]
    balances = @kucoin.get_account_balances
    @config["pairs"].keys.each do |pair|
      base_currency = pair.split("-").first
      balance = balances.find { |b| b[:currency] == base_currency }
      next unless balance && balance[:available] > 0

      candles = @kucoin.get_candles(pair, @config["trade_settings"]["candle_interval"], 1)
      current_price = candles&.first&.dig(:close) || 0.0
      position_value = balance[:available] * current_price
      if position_value >= 0.01
        positions[pair.to_s] << { entry_price: nil, amount: balance[:available], time: Time.now }
      else
        @logger.info("Ignoring #{pair} position: #{balance[:available]} at $#{position_value.round(4)} < $0.01")
      end
    end
    positions
  end
end
