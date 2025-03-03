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
    @open_positions = load_positions_from_kucoin
    @logger.positions("Initial positions: #{@open_positions.inspect}")
    total_value = fetch_account_value
    @logger.account_value(total_value.round(4))
  end

  def start
    @logger.info("Optimus starting with trade frequency: #{@config['trade_settings']['frequency']}s")
    @scheduler.every "#{@config['trade_settings']['frequency']}s", first_in: "0s" do
      analyze_all_pairs
    end
    @scheduler.join
  end

  private

  def analyze_all_pairs
    @logger.positions("Current open positions: #{@open_positions.inspect}")
    pair_data = {}
    @config["pairs"].keys.each do |pair|
      @open_positions[pair] ||= []
      begin
        candles = @kucoin.get_candles(pair, @config["trade_settings"]["candle_interval"], @config["trade_settings"]["candle_count"])
        if candles.nil? || candles.empty?
          @logger.warning("No candle data for #{pair} - skipping")
          pair_data[pair] = { trend: 0.0, volatility: 0.0, current_price: 0.0, volume_change: 0.0, candles: nil }
        else
          prices = candles.map { |c| c[:close] }
          volumes = candles.map { |c| c[:volume] }
          trend = ((prices.last - prices.first) / prices.first * 100).round(2)
          volatility = ((prices.max - prices.min) / prices.min * 100).round(2)
          volume_change = ((volumes.last - volumes.first) / volumes.first * 100).round(2) rescue 0.0
          pair_data[pair] = { trend: trend, volatility: volatility, current_price: prices.last, volume_change: volume_change, candles: candles }
        end
      rescue StandardError => e
        @logger.error("Failed to fetch candles for #{pair}: #{e.message}")
        pair_data[pair] = { trend: 0.0, volatility: 0.0, current_price: 0.0, volume_change: 0.0, candles: nil }
      end
    end

    # Build data with filtered positions for Grok prompt
    data = {}
    @config["pairs"].keys.each do |pair|
      data[pair] = pair_data[pair].slice(:trend, :volatility, :current_price, :volume_change) || { trend: 0.0, volatility: 0.0, current_price: 0.0, volume_change: 0.0 }
      data[pair][:candles] = pair_data[pair][:candles]
      if @open_positions[pair].any?
        significant_positions = @open_positions[pair].select do |pos|
          position_value = pos[:amount] * (pos[:entry_price] || data[pair][:current_price])
          position_value >= 0.01
        end
        if significant_positions.any?
          data[pair][:positions] = significant_positions.map do |pos|
            { entry_price: pos[:entry_price], amount: pos[:amount], entry_time: pos[:time].utc.strftime("%Y-%m-%d %H:%M:%S") }
          end
        end
      end
    end

    signals = @grok.analyze_market(data)
    @logger.signals("Signals received: #{signals.inspect}")

    # Execute trades
    @config["pairs"].keys.each do |pair|
      current_price = data[pair][:current_price]
      candles = data[pair][:candles]

      # Buy logic
      if signals[pair] == "buy" && @open_positions[pair].length < 3 && volatile?(candles)
        amount = @config["pairs"][pair]["trade_amount"]
        @kucoin.place_order(pair, "buy", amount)
        @open_positions[pair] << { entry_price: current_price, amount: amount, time: Time.now }
        @logger.trade("Bought #{amount} #{pair} at #{current_price}")
        @logger.info("Bought #{amount} #{pair} at #{current_price}")
        save_positions
        @logger.positions("Updated positions after buy: #{@open_positions.inspect}")
      end

      # Sell logic
      if @open_positions[pair].any?
        @open_positions[pair].each_with_index do |pos, idx|
          position_value = pos[:amount] * (pos[:entry_price] || current_price)
          if position_value < 0.01
            @logger.warning("Ignoring #{pair} position: #{pos[:amount]} at $#{position_value.round(4)} < $0.01")
            next
          end
          if should_sell?(pair, signals[pair], current_price, pos)
            @kucoin.place_order(pair, "sell", pos[:amount])
            @logger.trade("Sold #{pos[:amount]} #{pair} at #{current_price}, P&L: #{calculate_pnl(pair, current_price, pos)}")
            @logger.info("Sold #{pos[:amount]} #{pair} at #{current_price}, P&L: #{calculate_pnl(pair, current_price, pos)}")
            @open_positions[pair].delete_at(idx)
            save_positions
            @logger.positions("Updated positions after sell: #{@open_positions.inspect}")
          end
        end
        @open_positions[pair] = [] if @open_positions[pair].empty?
        save_positions if @open_positions[pair].empty?
      end
    end

    # Log trading account value after each cycle
    total_value = fetch_account_value
    @logger.account_value(total_value.round(4))
  end

  def volatile?(candles)
    return false if candles.nil? || candles.empty?
    prices = candles.map { |c| c[:close] }
    ((prices.max - prices.min) / prices.min * 100) > @config["risk"]["volatility_threshold"]
  end

  def should_sell?(pair, signal, current_price, position)
    profit_percent = if position[:entry_price]
      ((current_price - position[:entry_price]) / position[:entry_price] * 100).round(2)
    else
      0.0
    end
    age_hours = (Time.now - position[:time]) / 3600
    stop_loss = age_hours < 24 ? @config['risk']['stop_loss_short'].to_f : @config['risk']['stop_loss_long'].to_f
    profit_target = @config['risk']['profit_target'].to_f

    signal == 'sell' ||
    profit_percent >= profit_target ||
    profit_percent <= stop_loss
  end

  def calculate_pnl(pair, current_price, position)
    entry_price = position[:entry_price] || current_price
    ((current_price - entry_price) * position[:amount]).round(6)
  end

  def fetch_account_value
    # Fetch only trading account balances
    balances = @kucoin.get_account_balances("trade")
    total_usdt = 0.0

    balances.each do |account|
      currency = account[:currency]
      available = account[:available]

      if currency == "USDT"
        total_usdt += available
      else
        # Fetch current price in USDT for non-USDT assets
        pair = "#{currency}-USDT"
        if @config["pairs"].key?(pair)
          candles = @kucoin.get_candles(pair, @config["trade_settings"]["candle_interval"], 1)
          current_price = candles&.first&.dig(:close) || 0.0
          total_usdt += available * current_price
        end
      end
    end
    total_usdt
  end

  def save_positions
    File.write("positions.json", JSON.dump(@open_positions.map do |pair, positions|
      [ pair, positions.map { |p| { entry_price: p[:entry_price], amount: p[:amount], time: p[:time].to_s } } ]
    end.to_h))
  end

  def load_positions_from_kucoin
    positions = {}
    @config["pairs"].keys.each { |pair| positions[pair] = [] }
    balances = @kucoin.get_account_balances
    @config["pairs"].keys.each do |pair|
      base_currency = pair.split("-").first
      balance = balances.find { |b| b[:currency] == base_currency }
      if balance && balance[:available] > 0
        candles = @kucoin.get_candles(pair, @config["trade_settings"]["candle_interval"], 1)
        current_price = candles&.first&.dig(:close) || 0.0
        position_value = balance[:available] * current_price
        if position_value >= 0.01
          positions[pair] << {
            entry_price: nil,
            amount: balance[:available],
            time: Time.now
          }
        else
          @logger.warning("Ignoring #{pair} position: #{balance[:available]} at $#{position_value.round(4)} < $0.01")
        end
      end
    end
    positions
  end
end
