class FarmerLocationsController < ApplicationController
  def index
    fields = FarmerLocations::FIELDS.index_with { |field| params[field].to_s.strip }
    options = Rails.cache.fetch(["farmer-location-options-v2", fields], expires_in: 5.minutes) do
      FarmerLocations.options(fields)
    end
    render json: { success: true, options: options }
  end
end
