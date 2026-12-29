module Api
  module V1
    class FarmerWeatherController < ActionController::API
      def show
        login = authenticate_farmer!
        return unless login
        return render json: { success: false, message: "Farmer district is not available." }, status: :unprocessable_entity if login.district_name.blank?

        render json: { success: true, weather: FarmerWeatherService.for_location(district: login.district_name, state: login.state_name, block: login.block_name, gram: login.gram_panchayat_name, village: login.village_name, latitude: login.last_login_latitude, longitude: login.last_login_longitude) }
      rescue ArgumentError, StandardError => e
        render json: { success: false, message: e.message }, status: :service_unavailable
      end

      private
      def authenticate_farmer!
        login = FarmerApiToken.find_login(request.headers["Authorization"].to_s.sub(/\ABearer\s+/i, ""))
        return login if login
        render json: { success: false, error: "unauthorized", message: "Valid farmer token is required." }, status: :unauthorized
        nil
      end
    end
  end
end
