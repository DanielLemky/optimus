require "rufus-scheduler"
require "yaml"
require "json"
require_relative "kucoin_client"
require_relative "grok_client"

class Optimus
  def initialize
    @config = YAML.load_file("config/config.yml")
    @scheduler = Rufus::Scheduler.new
    @kucoin = KucoinClient.new
    @grok = GrokClient.new
    @open_positions = load_positions_from_kucoin
  end

  def start
    puts "Optimus starting..."
    @scheduler.every "1m", first_in: "0s" do
      analyze_all_pairs
    end
    @scheduler.join
  end

  private

  def analyze_all_pairs
    log("Current open positions: #{@open_positions.inspect}")
    pair_data = {}
    @config["watchlist"].each do |pair|
      @open_positions[pair] ||= []
      begin
        candles = @kucoin.get_candles(pair, "1min", 80)
        if candles.nil? || candles.empty?
          log("No candle data for #{pair} - skipping")
          pair_data[pair] = { trend: 0.0, volatility: 0.0, current_price: 0.0, candles: nil }
        else
          prices = candles.map { |c| c[:close] }
          trend = ((prices.last - prices.first) / prices.first * 100).round(2)
          volatility = ((prices.max - prices.min) / prices.min * 100).round(2)
          pair_data[pair] = { trend: trend, volatility: volatility, current_price: prices.last, candles: candles }
        end
      rescue StandardError => e
        log("Failed to fetch candles for #{pair}: #{e.message}")
        pair_data[pair] = { trend: 0.0, volatility: 0.0, current_price: 0.0, candles: nil }
      end
    end

    # Build data with filtered positions for Grok prompt
    data = {}
    @config["watchlist"].each do |pair|
      data[pair] = pair_data[pair].slice(:trend, :volatility, :current_price) || { trend: 0.0, volatility: 0.0, current_price: 0.0 }
      data[pair][:candles] = pair_data[pair][:candles]
      if @open_positions[pair].any?
        # Filter positions >= $0.01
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
    log("Signals received: #{signals.inspect}")

    # Execute trades
    @config["watchlist"].each do |pair|
      current_price = data[pair][:current_price]
      candles = data[pair][:candles]

      # Buy logic
      if signals[pair] == "buy" && @open_positions[pair].length < 3 && volatile?(candles)
        amount = @config["trade"]["amounts"][pair]
        @kucoin.place_order(pair, "buy", amount)
        @open_positions[pair] << { entry_price: current_price, amount: amount, time: Time.now }
        log_trade("Bought #{amount} #{pair} at #{current_price}")
        log("Bought #{amount} #{pair} at #{current_price}")
        save_positions
      end

      # Sell logic
      if @open_positions[pair].any?
        @open_positions[pair].each_with_index do |pos, idx|
          position_value = pos[:amount] * (pos[:entry_price] || current_price)
          if position_value < 0.01
            log("Ignoring #{pair} position: #{pos[:amount]} at $#{position_value.round(4)} < $0.01")
            next
          end
          if should_sell?(pair, signals[pair], current_price, pos)
            @kucoin.place_order(pair, "sell", pos[:amount])
            log_trade("Sold #{pos[:amount]} #{pair} at #{current_price}, P&L: #{calculate_pnl(pair, current_price, pos)}")
            log("Sold #{pos[:amount]} #{pair} at #{current_price}, P&L: #{calculate_pnl(pair, current_price, pos)}")
            @open_positions[pair].delete_at(idx)
            save_positions
          end
        end
        @open_positions.delete(pair) if @open_positions[pair].empty?
        save_positions if @open_positions[pair].empty?
      end
    end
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
      0.0  # Default to no profit/loss if no entry price
    end
    age_hours = (Time.now - position[:time]) / 3600
    stop_loss = age_hours < 24 ? @config['risk']['stop_loss_short'] : @config['risk']['stop_loss_long']

    signal == 'sell' ||
    profit_percent >= @config['risk']['profit_target'] ||
    profit_percent <= stop_loss
  end

  def calculate_pnl(pair, current_price, position)
    ((current_price - position[:entry_price]) * position[:amount]).round(6)
  end

  def log(message)
    timestamp = Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
    puts "[#{timestamp}] #{message}"
    File.open("logs/optimus.log", "a") { |f| f.puts "#{timestamp},#{message}" }
  end

  def log_trade(message)
    timestamp = Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
    puts "[#{timestamp}] #{message}"
    File.open("logs/trades.csv", "a") { |f| f.puts "#{timestamp},#{message}" }
  end

  def save_positions
    File.write("positions.json", JSON.dump(@open_positions.map do |pair, positions|
      [ pair, positions.map { |p| { entry_price: p[:entry_price], amount: p[:amount], time: p[:time].to_s } } ]
    end.to_h))
  end

  def load_positions_from_kucoin
    positions = {}
    @config["watchlist"].each { |pair| positions[pair] = [] }  # Initialize empty positions
    balances = @kucoin.get_account_balances
    @config["watchlist"].each do |pair|
      base_currency = pair.split("-").first  # e.g., "BTC" from "BTC-USDT"
      balance = balances.find { |b| b[:currency] == base_currency }
      if balance && balance[:available] > 0
        # Fetch current price to estimate value
        candles = @kucoin.get_candles(pair, "1min", 1)  # Get latest candle
        current_price = candles&.first&.dig(:close) || 0.0
        position_value = balance[:available] * current_price
        if position_value >= 0.01  # Only include if value >= $0.01
          positions[pair] << {
            entry_price: nil,  # Still nil initially
            amount: balance[:available],
            time: Time.now
          }
        else
          log("Ignoring #{pair} position: #{balance[:available]} at $#{position_value.round(4)} < $0.01")
        end
      end
    end
    positions
  end
end
