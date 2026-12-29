require "net/http"
require "json"

class FarmerWeatherService
  GEOCODING_URL = "https://geocoding-api.open-meteo.com/v1/search"
  WEATHER_URL = "https://api.open-meteo.com/v1/forecast"

  def self.for_location(district:, state: nil, block: nil, gram: nil, village: nil, latitude: nil, longitude: nil)
    district = district.to_s.strip
    block = block.to_s.strip
    gram = gram.to_s.strip
    village = village.to_s.strip
    state = state.to_s.strip
    raise ArgumentError, "District is required" if district.blank?

    location = if latitude.present? && longitude.present?
      { "name" => village.presence || district, "latitude" => latitude.to_f, "longitude" => longitude.to_f, "admin1" => state }
    else
      Rails.cache.fetch("farmer-weather-location/#{state.downcase}/#{district.downcase}", expires_in: 7.days) do
        get_json(GEOCODING_URL, name: [village, gram, block, district, state].compact_blank.join(", "), count: 1, language: "en", format: "json")["results"]&.first
      end
    end
    raise StandardError, "Weather location not found" unless location

    weather = Rails.cache.fetch("farmer-weather/#{location['latitude']}/#{location['longitude']}", expires_in: 30.minutes) do
      get_json(WEATHER_URL, latitude: location["latitude"], longitude: location["longitude"],
               current: "temperature_2m,relative_humidity_2m,apparent_temperature,precipitation,weather_code,wind_speed_10m",
               daily: "temperature_2m_max,temperature_2m_min,precipitation_probability_max,weather_code",
               forecast_days: 3, timezone: "auto")
    end

    { location: { name: location["name"], village: village.presence, block: block.presence, district: district, state: state.presence || location["admin1"],
                  latitude: location["latitude"], longitude: location["longitude"] },
      current: weather["current"], daily: weather["daily"], fetched_at: Time.current.iso8601 }
  end

  def self.get_json(url, params)
    uri = URI(url); uri.query = URI.encode_www_form(params)
    response = Net::HTTP.get_response(uri)
    raise StandardError, "Weather provider unavailable" unless response.is_a?(Net::HTTPSuccess)
    JSON.parse(response.body)
  end
  private_class_method :get_json
end
