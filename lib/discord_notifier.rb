require "httparty"
require "json"

class DiscordNotifier
  def initialize(webhook_url:, logger: nil)
    @webhook_url = webhook_url
    @logger = logger
  end

  def notify(message)
    message = "#{message}\n---"
    return if @webhook_url.nil? || @webhook_url.strip.empty?

    response = HTTParty.post(
      @webhook_url,
      headers: { "Content-Type" => "application/json" },
      body: { content: message }.to_json
    )

    unless response.success?
      @logger&.warning("Discord notification failed: #{response.code} #{response.body}")
    end
  rescue StandardError => e
    @logger&.error("Discord notification error: #{e.message}")
  end

  def enabled?
    @webhook_url && !@webhook_url.strip.empty?
  end
end
