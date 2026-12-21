module Api
  module V1
    # Shared read-only dropdowns used by both farmer and staff apps.
    # Keep farmer authentication scoped here, away from staff-only APIs.
    class CatalogueBaseController < BaseController
      private

      def authenticate_api_user!
        return if current_api_user || FarmerApiToken.find_login(bearer_token)

        render json: { success: false, message: "Unauthorized. Please login again." }, status: :unauthorized
      end
    end
  end
end
