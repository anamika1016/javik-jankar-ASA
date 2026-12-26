class FarmerLocationsController < ApplicationController
  def index
    render json: { success: true, options: FarmerLocations.options(params) }
  end
end
