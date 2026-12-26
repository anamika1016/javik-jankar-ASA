module Api
  module V1
    class FarmerProcurementRequestsController < FarmerFeedController
      before_action :load_login

      def index
        rows = own_requests.order(id: :desc)
        rows = rows.where("id < ?", params[:before_id].to_i) if params[:before_id].present?
        rows = rows.with_attached_crop_images.limit(50).to_a
        render json: { success: true, requests: rows.map { |row| payload(row) }, next_before_id: rows.last&.id }
      end

      def show
        render json: { success: true, request: payload(own_requests.find(params[:id])) }
      end

      # The farmer may edit only their own request. Omitted fields keep their
      # saved values, including the catalogue and location snapshot.
      def update
        row = own_requests.find(params[:id])
        input = params[:request].is_a?(ActionController::Parameters) ? params[:request] : params
        locations = location_values(input, base: row.attributes.slice(*FarmerProcurementRequest::LOCATION_FIELDS, "state_name"))
        return if performed?

        attributes = input.permit(:quantity, :unit, :delivery_location, :additional_note, :quality_grade, :expected_price)
        row.assign_attributes(attributes)
        row.assign_attributes(locations)
        row.uploads = input[:crop_images] if input.key?(:crop_images)

        catalogue_keys = %i[crop_season_id crop_type_id crop_id seed_crop_id seed_variety_id seed_product_id]
        if catalogue_keys.any? { |key| input.key?(key) }
          row.catalogue_details = form_catalogue(input).snapshot
          if row.catalogue_details.empty?
            return render json: { success: false, message: "Select a crop or seed product before updating." }, status: :unprocessable_entity
          end
        end

        if row.save
          render json: { success: true, message: "Request updated successfully.", request: payload(row) }
        else
          render json: { success: false, message: row.errors.full_messages.to_sentence, errors: row.errors.full_messages }, status: :unprocessable_entity
        end
      end

      def destroy
        row = own_requests.find(params[:id])
        row.destroy!
        render json: { success: true, message: "Request deleted successfully.", id: row.id }
      end

      # Initial values come from this farmer, never from another user's id.
      # Refresh options with the current selections after changing a parent.
      def form_options
        values = location_values(params)
        return if performed?

        options = FarmerLocations.options(values).slice(*FarmerProcurementRequest::LOCATION_FIELDS)
        FarmerProcurementRequest::LOCATION_FIELDS.each do |field|
          value = values[field]
          next if value.blank?
          label = field == "state_id" ? values["state_name"].presence || value : value
          options[field] << [label, value] unless options[field].any? { |_, id| id.to_s == value }
        end
        if @login.state_id.present?
          options["state_id"] = [[@login.state_name.presence || @login.state_id, @login.state_id]]
        end
        render json: { success: true, defaults: profile_locations, selected: values,
          state_locked: @login.state_id.present?, options: options,
          catalogue: form_catalogue(params).options, units: FarmerProcurementCatalogue.units }
      end

      def create
        input = params[:request].is_a?(ActionController::Parameters) ? params[:request] : params
        locations = location_values(input)
        return if performed?

        row = own_requests.new(input.permit(:quantity, :unit, :delivery_location, :additional_note, :quality_grade, :expected_price))
        row.assign_attributes(locations)
        row.uploads = input[:crop_images] if input.key?(:crop_images)
        row.catalogue_details = form_catalogue(input).snapshot
        selected_parent = %i[crop_season_id crop_type_id seed_crop_id seed_variety_id].any? { |key| input[key].present? }
        if selected_parent && row.catalogue_details.empty?
          return render json: { success: false, message: "Select a crop or seed product before submitting." }, status: :unprocessable_entity
        end
        if row.save
          render json: { success: true, message: "Request submitted successfully.", request: payload(row) }, status: :created
        else
          render json: { success: false, message: row.errors.full_messages.to_sentence, errors: row.errors.full_messages }, status: :unprocessable_entity
        end
      end

      rescue_from FarmerProcurementCatalogue::InvalidSelection do |error|
        render json: { success: false, message: error.message }, status: :unprocessable_entity
      end

      rescue_from ActiveRecord::RecordNotFound do
        render json: { success: false, message: "Request not found." }, status: :not_found
      end

      private

      def profile_locations
        @login.attributes.slice(*FarmerProcurementRequest::LOCATION_FIELDS, "state_name")
      end

      def location_values(input, base: nil)
        fields = FarmerProcurementRequest::LOCATION_FIELDS
        if @login.state_id.present? && input[:state_id].present? && input[:state_id].to_s.strip != @login.state_id
          render json: { success: false, message: "State must match the logged-in farmer's state." }, status: :unprocessable_entity
          return
        end
        values = base || profile_locations
        parent_changed = false
        fields.each do |field|
          # A changed district/block clears inherited children, so an old
          # village cannot silently accompany a newly selected district.
          if input.key?(field)
            value = field == "state_id" && @login.state_id.present? ? @login.state_id : input[field].to_s.strip.presence
            parent_changed ||= value != values[field]
            values[field] = value
          elsif parent_changed
            values[field] = nil
          end
        end
        if @login.state_id.present?
          values["state_id"] = @login.state_id
          values["state_name"] = @login.state_name
        elsif values["state_id"].present?
          values["state_name"] = FarmerLocations.state_options.find { |_, id| id.to_s == values["state_id"] }&.first
          unless values["state_name"]
            render json: { success: false, message: "Select a valid state." }, status: :unprocessable_entity
          end
        else
          values["state_name"] = @login.state_name
        end
        values
      end

      def load_login
        @login = authenticate_farmer!
      end

      def request_kind
        request.path.include?("seed-purchase-requests") ? "seed_purchase" : "crop_sale"
      end

      def own_requests
        FarmerProcurementRequest.where(farmer_app_login: @login, request_kind: request_kind)
      end

      def form_catalogue(input)
        FarmerProcurementCatalogue.new(kind: request_kind, input: input, base_url: request.base_url)
      end

      def payload(row)
        row.as_json(only: %i[id request_kind quantity unit delivery_location additional_note quality_grade expected_price status catalogue_details state_id state_name district_name block_name gram_panchayat_name village_name created_at updated_at]).merge(
          "crop_images" => row.crop_images.map { |image| { id: image.id, url: rails_blob_url(image), filename: image.filename.to_s } })
      end
    end
  end
end
