require "net/http"
require "uri"
require "json"
require "digest"

# Reads a farmer out of the ASA register by mobile or Aadhaar. Shared by the
# Farmer 360 web page and the Android login API so both see the same record.
# Read-only -- this never writes to the register.
#
# Every call here is a round trip to another server, so a farmer logging in
# would otherwise wait for it twice: once to send the OTP and again to verify
# it. The answer is cached for a few minutes, which makes verify a cache hit
# and returns the app a token immediately.
class FarmerRegisterLookup
  ENDPOINT = "https://asa.ploughmanagro.com/api/farmer_details_by_identifier".freeze
  # The register normally answers in well under a second. A long wait here is
  # the register being unreachable, and the app is better told that quickly
  # than left on a spinner.
  OPEN_TIMEOUT = 3
  READ_TIMEOUT = 8
  CACHE_TTL = 5.minutes
  # A farmer who is not in the register will not appear a second later either;
  # remembering the miss briefly stops a retrying app from hammering it.
  MISS_CACHE_TTL = 30.seconds

  Result = Struct.new(:farmer, :error, :http_status, keyword_init: true) do
    def found?
      farmer.present?
    end
  end

  def self.by_mobile(mobile_no, refresh: false)
    new(mobile_no: mobile_no).call(refresh: refresh)
  end

  def self.by_aadhaar(aadhaar_no, refresh: false)
    new(aadhaar_no: aadhaar_no).call(refresh: refresh)
  end

  def initialize(mobile_no: nil, aadhaar_no: nil)
    @mobile_no = mobile_no.to_s.gsub(/\D/, "")
    @aadhaar_no = aadhaar_no.to_s.gsub(/\D/, "")
  end

  def call(refresh: false)
    return Result.new(error: "Mobile number or Aadhaar number is required.") if query_params.blank?

    Rails.cache.delete(cache_key) if refresh
    cached = Rails.cache.read(cache_key)
    return Result.new(**cached) if cached.is_a?(Hash)

    result = with_land_details(fetch)
    # Transport failures are not cached: the next attempt should really retry.
    if result.found?
      Rails.cache.write(cache_key, { farmer: result.farmer }, expires_in: CACHE_TTL)
    elsif result.error == "Farmer Not Found"
      Rails.cache.write(cache_key, { error: result.error }, expires_in: MISS_CACHE_TTL)
    end
    result
  end

  private

  attr_reader :mobile_no, :aadhaar_no

  # Asked by mobile, the register answers without land_details; asked by
  # Aadhaar it includes them. Land is where the farmer's state comes from,
  # and the state decides which news and videos reach them -- so a farmer who
  # signed in with their mobile had no state and only ever received the
  # All States feed.
  #
  # The mobile answer does carry the Aadhaar, so ask again with that. The
  # second answer is cached under its own key, so this costs one extra call
  # per farmer per cache window, not per request.
  def with_land_details(result)
    return result unless mobile_no.present? && result.found?
    return result if FarmerAppLogin.land_rows(result.farmer).any?

    aadhaar = result.farmer["aadhaar_no"].presence || result.farmer["aadhaar_card_no"].presence
    return result if aadhaar.blank?

    detailed = self.class.by_aadhaar(aadhaar)
    return result unless detailed.found? && FarmerAppLogin.land_rows(detailed.farmer).any?

    Result.new(farmer: result.farmer.merge(detailed.farmer))
  end

  def fetch
    response = get(uri)
    unless response.is_a?(Net::HTTPSuccess)
      return Result.new(error: "Farmer register is temporarily unavailable. Please try again later.", http_status: :service_unavailable)
    end

    payload = JSON.parse(response.body)
    farmer = payload["result"]
    if payload["status"] == false || farmer.blank?
      return Result.new(error: payload["message"].presence || "Farmer Not Found")
    end

    # Newer register responses wrap the farmer inside farmer_family and put
    # the actual farmer rows in farmers_attributes. Flatten that response at
    # the boundary so all callers receive the same farmer payload.
    if farmer.is_a?(Hash) && farmer["farmer_family"].is_a?(Hash)
      family = farmer["farmer_family"]
      farmers = family["farmers_attributes"]
      farmer_row = farmers.first if farmers.is_a?(Array)
      farmer_row ||= farmers if farmers.is_a?(Hash)
      if farmer_row.is_a?(Hash)
        farmer = farmer.merge(family.except("farmers_attributes"), farmer_row)
      end
    end

    # The register has used more than one name for this field across its API
    # versions. Farmer login expects the canonical mobile_no key, so normalize
    # the response once at the boundary instead of making every caller handle
    # the different response shapes.
    if farmer.is_a?(Hash) && farmer["mobile_no"].blank?
      registered_mobile = farmer["mobile"].presence || farmer["mobile_number"].presence ||
        farmer["phone"].presence || farmer["phone_number"].presence
      farmer = farmer.merge("mobile_no" => registered_mobile) if registered_mobile.present?
    end

    Result.new(farmer: farmer)
  rescue AsaApiClient::AuthenticationError => error
    Rails.logger.warn("Farmer register authentication failed (#{error.class})")
    Result.new(error: "Farmer register authentication is unavailable. Please contact support.", http_status: :service_unavailable)
  rescue StandardError => error
    # The identifier is not logged: it is an Aadhaar or a personal mobile.
    Rails.logger.warn("Farmer register lookup failed: #{error.class} - #{error.message}")
    Result.new(error: "Farmer register is not reachable right now.", http_status: :service_unavailable)
  end

  # The identifier is hashed rather than placed in the key, so an Aadhaar
  # never lands in the cache store or in a cache-key log line.
  def cache_key
    kind, value = query_params.first
    ["farmer-register-lookup-v1", kind, Digest::SHA256.hexdigest("#{kind}:#{value}")].join(":")
  end

  def query_params
    return { mobile_no: mobile_no } if mobile_no.present?
    return { aadhaar_no: aadhaar_no } if aadhaar_no.present?

    {}
  end

  def uri
    uri = URI(ENDPOINT)
    uri.query = URI.encode_www_form(query_params)
    uri
  end

  def get(uri)
    AsaApiClient.get(uri, open_timeout: OPEN_TIMEOUT, read_timeout: READ_TIMEOUT)
  end
end
