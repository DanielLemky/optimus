require "logger"
require "fileutils"

class BotLogger
  TIMESTAMP_FORMAT = "%Y-%m-%d %H:%M:%S".freeze

  def initialize(base_path: "logs")
    @base_path = base_path
    FileUtils.mkdir_p(@base_path)
    setup_loggers
  end

  def info(message)
    @main_logger.info(message)
  end

  def warning(message)
    formatted = format_line("WARNING", message)
    puts(formatted)
    @main_logger.warn(message)
  end

  def error(message)
    formatted = format_line("ERROR", message)
    puts(formatted)
    @main_logger.error(message)
  end

  def trade(message)
    append(@trades_path, "#{timestamp} -- #{message}")
  end

  def signals(message)
    append(@signals_path, "[#{timestamp}] #{message}")
  end

  def positions(message)
    append(@positions_path, "[#{timestamp}] #{message}")
  end

  def account_value(message)
    append(@account_value_path, "[#{timestamp}] #{message}")
  end

  private

  def setup_loggers
    @main_logger = Logger.new(File.join(@base_path, "optimus.log"), "daily")
    @main_logger.formatter = proc do |severity, datetime, _progname, msg|
      "[#{datetime.utc.strftime(TIMESTAMP_FORMAT)}] #{severity}: #{msg}\n"
    end

    @trades_path = File.join(@base_path, "trades.csv")
    @signals_path = File.join(@base_path, "signals.log")
    @positions_path = File.join(@base_path, "positions.log")
    @account_value_path = File.join(@base_path, "account_value.log")
  end

  def append(path, line)
    File.open(path, "a") { |f| f.puts(line) }
  end

  def timestamp
    Time.now.utc.strftime(TIMESTAMP_FORMAT)
  end

  def format_line(level, message)
    "[#{timestamp}] #{level}: #{message}"
  end
end
