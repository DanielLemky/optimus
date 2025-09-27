require "json"
require "time"

class PositionStore
  def initialize(path: "positions.json", logger: nil)
    @path = path
    @logger = logger
  end

  def load(pairs)
    return default_positions(pairs) unless File.exist?(@path)

    json_data = JSON.parse(File.read(@path), symbolize_names: true)
    merged = default_positions(pairs)
    json_data.each do |pair, positions|
      merged[pair.to_s] = Array(positions).map do |pos|
        {
          entry_price: pos[:entry_price]&.to_f,
          amount: pos[:amount].to_f,
          target_price: pos[:target_price]&.to_f,
          stop_price: pos[:stop_price]&.to_f,
          time: Time.parse(pos[:time])
        }
      end
    end
    merged
  rescue JSON::ParserError, TypeError, ArgumentError => e
    @logger&.error("Failed to load #{@path}: #{e.message}") if @logger
    default_positions(pairs)
  end

  def save(open_positions)
    payload = open_positions.transform_values do |positions|
      positions.map do |pos|
        time_value = pos[:time]
        iso_time = if time_value.respond_to?(:iso8601)
                     time_value.iso8601
                   else
                     time_value.to_s
                   end
        {
          entry_price: pos[:entry_price],
          amount: pos[:amount],
          target_price: pos[:target_price],
          stop_price: pos[:stop_price],
          time: iso_time
        }
      end
    end
    File.write(@path, JSON.dump(payload))
  end

  private

  def default_positions(pairs)
    Hash[pairs.map { |pair| [pair.to_s, []] }]
  end
end
