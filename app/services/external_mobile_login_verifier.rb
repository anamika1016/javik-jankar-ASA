require "net/http"
require "uri"
require "json"

# Verifies an already authenticated application user in the linked software.
# The linked software receives only the user's registered mobile number; the
# password is never forwarded.
class ExternalMobileLoginVerifier
  OPEN_TIMEOUT = 3
  READ_TIMEOUT = 8

  Result = Struct.new(:verified, :token, :error, keyword_init: true) do
    def verified?
      verified == true
    end
  end

  def self.call(mobile_no)
    new(mobile_no).call
  end

  def initialize(mobile_no)
    @mobile_no = mobile_no.to_s.gsub(/\D/, "")
  end

  def call
    return Result.new(error: "Registered mobile number not found.") if @mobile_no.blank?
    return Result.new(error: "External login verification is not configured.") if endpoint.blank?

    response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https",
      open_timeout: OPEN_TIMEOUT, read_timeout: READ_TIMEOUT) do |http|
      request = Net::HTTP::Post.new(uri.request_uri)
      request["Content-Type"] = "application/json"
      request["Accept"] = "application/json"
      request["Authorization"] = "Bearer #{api_key}" if api_key.present?
      request.body = { mobile_no: @mobile_no }.to_json
      http.request(request)
    end

    payload = JSON.parse(response.body)
    unless response.is_a?(Net::HTTPSuccess)
      return Result.new(error: payload["message"].presence || "Mobile verification failed.")
    end

    success = payload["success"] == true || payload["status"] == true || payload["verified"] == true
    return Result.new(error: payload["message"].presence || "Mobile number is not registered in the linked software.") unless success

    token = payload["token"].presence || payload.dig("data", "token").presence
    return Result.new(error: "Linked software did not return a verification token.") if token.blank?

    Result.new(verified: true, token: token)
  rescue JSON::ParserError
    Result.new(error: "Linked software returned an invalid response.")
  rescue StandardError => e
    Rails.logger.warn("External mobile verification failed: #{e.class} - #{e.message}")
    Result.new(error: "Linked software is not reachable right now. Please try again later.")
  end

  private

  def endpoint
    ENV["EXTERNAL_LOGIN_VERIFICATION_URL"].to_s.strip
  end

  def api_key
    ENV["EXTERNAL_LOGIN_VERIFICATION_API_KEY"].to_s.strip
  end

  def uri
    @uri ||= URI.parse(endpoint)
  end
end
