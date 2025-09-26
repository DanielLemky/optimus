require "logger"
require "fileutils"

class BotLogger
  TIMESTAMP_FORMAT = "%Y-%m-%d %H:%M:%S".freeze
  SEVERITY_ICONS = {
    "INFO" => "ℹ️",
    "WARN" => "⚠️",
    "ERROR" => "❌",
    "FATAL" => "⛔",
    "UNKNOWN" => "❔"
  }.freeze
  STREAM_ICONS = {
    info: "ℹ️",
    warning: "⚠️",
    error: "❌",
    trade: "💱",
    signals: "📡",
    positions: "📊",
    account: "💰"
  }.freeze

  def initialize(base_path: "logs")
    @base_path = base_path
    FileUtils.mkdir_p(@base_path)
    setup_loggers
  end

  def info(message)
    line = format_console(:info, message)
    puts(line)
    @main_logger.info(message)
  end

  def warning(message)
    line = format_console(:warning, message)
    puts(line)
    @main_logger.warn(message)
  end

  def error(message)
    line = format_console(:error, message)
    puts(line)
    @main_logger.error(message)
  end

  def trade(message)
    icon = STREAM_ICONS[:trade]
    append(@trades_path, "#{timestamp} -- #{icon} #{message}")
    puts(format_console(:trade, message))
  end

  def signals(message)
    icon = STREAM_ICONS[:signals]
    append(@signals_path, "[#{timestamp}] #{icon} #{message}")
  end

  def positions(message)
    icon = STREAM_ICONS[:positions]
    append(@positions_path, "[#{timestamp}] #{icon} #{message}")
    puts(format_console(:positions, message))
  end

  def account_value(message)
    icon = STREAM_ICONS[:account]
    append(@account_value_path, "[#{timestamp}] #{icon} #{message}")
  end

  private

  def setup_loggers
    @main_logger = Logger.new(File.join(@base_path, "optimus.log"), "daily")
    @main_logger.formatter = proc do |severity, datetime, _progname, msg|
      icon = SEVERITY_ICONS.fetch(severity, "📝")
      "[#{datetime.utc.strftime(TIMESTAMP_FORMAT)}] #{icon} #{severity}: #{msg}\n"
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

  def format_console(stream, message)
    icon = STREAM_ICONS.fetch(stream, "📝")
    "#{icon}  #{message}"
  end
end
