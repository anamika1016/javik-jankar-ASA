# frozen_string_literal: true

require "net/http"
require "json"

# Server-side ASA authentication shared by the block-wise farmer lookups.
class AsaApiClient
  class AuthenticationError < StandardError; end

  TOKEN_CACHE_KEY = "asa-oauth-access-token-v1"
  TOKEN_LOCK = Mutex.new

  def self.get(uri, open_timeout: 4, read_timeout: 12)
    unless uri.is_a?(URI::HTTPS) && uri.host == "asa.ploughmanagro.com"
      raise ArgumentError, "Unsupported ASA endpoint"
    end

    token = access_token
    response = request(uri, token, open_timeout, read_timeout)
    if response.code.to_i == 401 && setting(:access_token).blank?
      TOKEN_LOCK.synchronize do
        Rails.cache.delete(TOKEN_CACHE_KEY) if Rails.cache.read(TOKEN_CACHE_KEY) == token
      end
      response = request(uri, access_token, open_timeout, read_timeout)
    end
    raise AuthenticationError, "ASA authentication rejected; configure a valid ASA access token" if response.code.to_i == 401

    response
  end

  def self.access_token
    configured = setting(:access_token)
    return configured if configured.present?

    TOKEN_LOCK.synchronize do
      cached = Rails.cache.read(TOKEN_CACHE_KEY)
      return cached if cached.present?

      username = setting(:username)
      otp = setting(:otp_code)
      if username.blank? || otp.blank?
        raise AuthenticationError, "Configure ASA_API_ACCESS_TOKEN or ASA_API_USERNAME and ASA_API_OTP_CODE"
      end

      uri = URI("https://asa.ploughmanagro.com/oauth/token")
      request = Net::HTTP::Post.new(uri)
      request["Content-Type"] = "application/json"
      request["Accept"] = "application/json"
      request.body = JSON.generate(username: username, otp_code: otp, grant_type: "password")
      response = Net::HTTP.start(uri.hostname, uri.port, use_ssl: true, open_timeout: 4, read_timeout: 12) do |http|
        http.request(request)
      end
      payload = JSON.parse(response.body)
      unless payload.is_a?(Hash)
        raise AuthenticationError, "ASA token API returned an invalid response"
      end
      result = payload["result"].is_a?(Hash) ? payload["result"] : payload
      token = result["access_token"]
      unless response.is_a?(Net::HTTPSuccess) && token.is_a?(String) && token.present?
        raise AuthenticationError, "ASA token API did not issue an access token; verify OTP or configure ASA_API_ACCESS_TOKEN"
      end

      ttl = Integer(result["expires_in"], exception: false)
      ttl = ttl && ttl.positive? ? [ttl - 30, 1].max : 5.minutes
      Rails.cache.write(TOKEN_CACHE_KEY, token, expires_in: ttl)
      token
    end
  rescue JSON::ParserError
    raise AuthenticationError, "ASA token API returned an invalid response"
  end

  def self.setting(key)
    configured = ENV["ASA_API_#{key.to_s.upcase}"].presence || Rails.application.credentials.dig(:asa_api, key)
    return configured if configured.present? || Rails.env.test?

    path = Rails.root.join("config", "asa_api.local.json")
    return unless path.file?

    settings = JSON.parse(path.read)
    raise AuthenticationError, "ASA local configuration must be a JSON object" unless settings.is_a?(Hash)

    settings[key.to_s].presence
  rescue JSON::ParserError
    raise AuthenticationError, "ASA local configuration is invalid JSON"
  end

  def self.request(uri, token, open_timeout, read_timeout)
    request = Net::HTTP::Get.new(uri)
    request["Accept"] = "application/json"
    request["Authorization"] = "Bearer #{token}"
    Net::HTTP.start(uri.hostname, uri.port, use_ssl: true, open_timeout: open_timeout, read_timeout: read_timeout) do |http|
      http.request(request)
    end
  end
  private_class_method :setting, :request
end
