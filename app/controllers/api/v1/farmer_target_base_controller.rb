module Api
  module V1
    class FarmerTargetBaseController < BaseController
      private

      def current_app_user
        current_api_user_payload
      end

      def farmer_target_api(module_slug = self.class::MODULE_SLUG)
        FarmerTargetApi.new(
          current_app_user: current_app_user,
          module_slug: module_slug,
          exclude_record_id: edit_record_id
        )
      end

      # Collection endpoints are also used while editing.  Mobile clients send
      # the edited row as record_id (older builds used id), and that row must be
      # excluded from the "already completed" farmer calculation so its saved
      # farmers remain available and checked on the edit form.
      def edit_record_id
        params[:record_id].presence || params[:id].presence
      end

      def render_list(resource_key)
        records = farmer_target_api.list
        render json: {
          success: true,
          message: "#{self.class::RESOURCE_TITLE} list fetched successfully.",
          resource_key => records,
          count: records.size
        }, status: :ok
      end

      def render_show
        record = farmer_target_api.find(params[:id])
        unless record
          return render json: { success: false, message: "#{self.class::RESOURCE_TITLE} record not found." }, status: :not_found
        end

        body = { success: true }
        body[self.class::RESOURCE_KEY.singularize] = farmer_target_api.record_payload(record)
        render json: body, status: :ok
      end

      def render_create
        merge_json_body_params!
        attrs = create_attrs
        result = farmer_target_api.create(attrs)

        unless result[:success]
          Rails.logger.warn(
            "Farmer target create rejected resource=#{self.class::RESOURCE_KEY} " \
            "errors=#{Array(result[:errors]).join(' | ')}"
          )
          return render json: {
            success: false,
            message: "#{self.class::RESOURCE_TITLE} save failed.",
            errors: result[:errors]
          }, status: :unprocessable_entity
        end

        body = {
          success: true,
          message: "#{self.class::RESOURCE_TITLE} saved successfully."
        }
        body[self.class::RESOURCE_KEY.singularize] = farmer_target_api.record_payload(result[:record])
        render json: body, status: :created
      end

      def render_update
        merge_json_body_params!
        api = farmer_target_api
        record = api.find(params[:id])
        unless record
          return render json: { success: false, message: "#{self.class::RESOURCE_TITLE} record not found." }, status: :not_found
        end

        result = api.update(record, update_attrs)

        unless result[:success]
          return render json: {
            success: false,
            message: "#{self.class::RESOURCE_TITLE} update failed.",
            errors: result[:errors]
          }, status: :unprocessable_entity
        end

        # The record itself is untouched until the Agronomist approves, so the
        # app is told the edit is waiting rather than being shown it as saved.
        if result[:pending_approval]
          return render json: {
            success: true,
            pending_approval: true,
            message: "#{self.class::RESOURCE_TITLE} changes submitted for approval.",
            approval_status: TrainingEditApproval.status_label(result[:revision]),
            approval_request_id: result[:revision]&.id
          }, status: :accepted
        end

        ignored = Array(result[:ignored_fields])
        body = {
          success: true,
          pending_approval: false,
          message: if ignored.any?
            "#{self.class::RESOURCE_TITLE} updated, but #{ignored.join(', ')} " \
              "could not be changed here - #{ignored.size == 1 ? 'it belongs' : 'they belong'} " \
              "to the Jeevika Jankar or the mapped target."
          else
            "#{self.class::RESOURCE_TITLE} updated successfully."
          end,
          ignored_fields: ignored
        }
        body[self.class::RESOURCE_KEY.singularize] = api.record_payload(result[:record])
        render json: body, status: :ok
      end

      def render_form_options
        filters = params.permit(
          :target_mapping_id, :month, :ics, :village, :main_activity, :sub_activity,
          :fco_id, :fpo_id, :vrp_id, :jeevika_jankar_id
        )
        render json: {
          success: true,
          options: farmer_target_api.form_options(filters: filters)
        }, status: :ok
      end

      def create_attrs
        raw = params[self.class::PARAM_KEY].presence || params[:module_record].presence || params
        if raw.respond_to?(:to_unsafe_h)
          raw.to_unsafe_h.except("controller", "action", "format", "token", "authenticity_token", self.class::PARAM_KEY.to_s, "module_record")
        else
          Hash(raw)
        end
      end

      # The record id travels in the URL, so it must not be written into the
      # record's own data alongside the fields being edited.
      def update_attrs
        create_attrs.except("id")
      end

      def merge_json_body_params!
        return if request.content_type.to_s.include?("multipart")
        return unless request.body.present?

        body = request.raw_post.to_s
        return if body.blank?

        json = JSON.parse(body)
        return unless json.is_a?(Hash)

        json.each { |key, value| params[key] = value if params[key].blank? }
      rescue JSON::ParserError
        nil
      end
    end
  end
end
