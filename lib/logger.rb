class Logger
  def initialize
    @base_path = "logs"
    Dir.mkdir(@base_path) unless Dir.exist?(@base_path)
  end

  def info(message)
    timestamp = Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
    puts "[#{timestamp}] INFO: #{message}"
    File.open("#{@base_path}/optimus.log", "a") { |f| f.puts "[#{timestamp}] INFO: #{message}" }
  end

  def warning(message)
    timestamp = Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
    puts "[#{timestamp}] WARNING: #{message}"
    File.open("#{@base_path}/optimus.log", "a") { |f| f.puts "[#{timestamp}] WARNING: #{message}" }
  end

  def error(message)
    timestamp = Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
    puts "[#{timestamp}] ERROR: #{message}"
    File.open("#{@base_path}/optimus.log", "a") { |f| f.puts "[#{timestamp}] ERROR: #{message}" }
  end

  def trade(message)
    timestamp = Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
    puts "[#{timestamp}] TRADE: #{message}"
    File.open("#{@base_path}/trades.csv", "a") { |f| f.puts "#{timestamp},#{message}" }
  end

  def signals(message)
    timestamp = Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
    puts "[#{timestamp}] SIGNALS: #{message}"
    File.open("#{@base_path}/signals.log", "a") { |f| f.puts "[#{timestamp}] #{message}" }
  end

  def positions(message)
    timestamp = Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
    puts "[#{timestamp}] POSITIONS: #{message}"
    File.open("#{@base_path}/positions.log", "a") { |f| f.puts "[#{timestamp}] #{message}" }
  end

  def account_value(value)
    timestamp = Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
    puts "[#{timestamp}] ACCOUNT VALUE: #{value} USDT"
    File.open("#{@base_path}/account_value.log", "a") { |f| f.puts "[#{timestamp}] #{value}" }
  end
end
