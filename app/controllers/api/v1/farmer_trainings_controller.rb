module Api
  module V1
    class FarmerTrainingsController < FarmerTargetBaseController
      MODULE_SLUG = "training-form".freeze
      RESOURCE_TITLE = "Farmer Training Form".freeze
      RESOURCE_KEY = "farmer_trainings".freeze
      PARAM_KEY = :farmer_training

      def index
        render_list(RESOURCE_KEY)
      end

      def show
        render_show
      end

      def photos
        record = farmer_target_api.find(params[:id])
        unless record
          return render json: { success: false, message: "Farmer Training Form record not found." }, status: :not_found
        end

        paths = training_photo_paths(record)
        photos = paths.map.with_index do |path, index|
          {
            id: index + 1,
            url: path.to_s.match?(/\Ahttps?:\/\//i) ? path : "#{request.base_url}#{path}",
            filename: File.basename(path.to_s)
          }
        end

        render json: {
          success: true,
          farmer_training_id: record.id,
          photo_count: photos.size,
          photos: photos
        }, status: :ok
      end

      def create
        render_create
      end

      def update
        render_update
      end

      def form_options
        render_form_options
      end

      def form_data
        api = farmer_target_api
        options = api.form_options(filters: params.permit(
          :target_mapping_id, :month, :ics, :village, :main_activity, :sub_activity,
          :fco_id, :fpo_id
        ))
        mappings = filter_form_mappings(Array(options[:target_mappings]))
        if params[:target_mapping_id].present?
          selected_mapping_id = params[:target_mapping_id].to_s
          mappings = mappings.select { |mapping| mapping[:target_mapping_id].to_s == selected_mapping_id }
          live_result = api.live_training_farmers(params.permit(:target_mapping_id, :month, :ics,
            :village, :main_activity, :sub_activity, :fco_id, :fco_name))
          farmers = Array(live_result[:farmers]).map do |farmer|
            farmer.merge(in_target: !!farmer[:is_target])
          end
          completed_farmer_ids = Array(live_result[:completed_farmer_ids]).map(&:to_s).uniq
          completed_ids = completed_farmer_ids.to_set
          available_farmers = farmers.reject { |farmer| completed_ids.include?(farmer[:id].to_s) }
          target_farmers = farmers.select { |farmer| farmer[:in_target] }
          other_village_farmers = farmers.reject { |farmer| farmer[:in_target] }
          mappings = mappings.map do |mapping|
            mapping.merge(farmers: farmers, available_farmers: available_farmers,
              target_farmers: target_farmers, other_village_farmers: other_village_farmers,
              completed_farmer_ids: completed_farmer_ids)
          end
        else
          farmers, available_farmers, completed_farmer_ids = farmer_lists_for(mappings)
          target_farmers = []
          other_village_farmers = []
        end

        render json: {
          success: true,
          message: "Farmer Training form data fetched successfully.",
          filters: form_filter_payload,
          form_fields: options[:form_fields],
          current_vrp: options[:current_vrp],
          autofill: options[:autofill],
          people_options: options[:people_options],
          options: {
            months: Array(options[:months]),
            fcos: named_options(mappings, :fco_id, :fco_name),
            fpos: named_options(mappings, :fpo_id, :fpo_name),
            ics: option_values(mappings, :ics),
            villages: option_values(mappings, :village),
            main_activities: option_values(mappings, :main_activity),
            sub_activities: option_values(mappings, :sub_activity),
            training_methods: options[:training_methods]
          },
          target_mappings: mappings,
          farmers: farmers,
          available_farmers: available_farmers,
          target_farmers: target_farmers,
          other_village_farmers: other_village_farmers,
          farmer_count: farmers.size,
          available_farmer_count: available_farmers.size
        }, status: :ok
      end

      def farmers
        result = live_training_farmers
        done = Array(result[:completed_farmer_ids]).map(&:to_s).to_set
        all_farmers = Array(result[:farmers])
        available = all_farmers.reject { |farmer| done.include?(farmer[:id].to_s) }

        render json: {
          success: true,
          message: "Farmer Training farmer list fetched successfully.",
          filters: form_filter_payload,
          target_mapping_ids: result[:target_mapping_ids],
          farmers: available,
          count: available.size,
          all_farmer_count: all_farmers.size,
          target_farmer_count: available.count { |farmer| farmer[:is_target] },
          other_village_farmer_count: available.count { |farmer| !farmer[:is_target] },
          completed_farmer_ids: result[:completed_farmer_ids]
        }, status: :ok
      end

      def months
        values = Array(farmer_target_api.month_options)

        render json: {
          success: true,
          message: "Farmer Training months fetched successfully.",
          months: values.map { |month| { id: month, name: month } },
          count: values.size
        }, status: :ok
      end

      def mapped_farmers
        result = live_training_farmers
        done = Array(result[:completed_farmer_ids]).map(&:to_s).to_set
        rows = Array(result[:farmers]).map do |farmer|
          completed = done.include?(farmer[:id].to_s)
          farmer.merge(is_completed: completed, is_available: !completed)
        end

        render json: {
          success: true,
          message: "Mapped Farmer list fetched successfully.",
          filters: form_filter_payload,
          target_mapping_ids: result[:target_mapping_ids],
          mapped_farmers: rows,
          count: rows.size,
          available_count: rows.count { |farmer| farmer[:is_available] },
          completed_count: rows.count { |farmer| farmer[:is_completed] },
          target_farmer_count: rows.count { |farmer| farmer[:is_target] },
          other_village_farmer_count: rows.count { |farmer| !farmer[:is_target] }
        }, status: :ok
      end

      private

      def live_training_farmers
        farmer_target_api.live_training_farmers(
          params.permit(:month, :ics, :village, :main_activity, :sub_activity,
            :fco_id, :fpo_id, :fco_name, :fpo_name)
        )
      end

      def filter_form_mappings(mappings)
        # Once a target id has been selected it is the source of truth. Mobile
        # clients echo the grouped activity label (which may contain several
        # sub activities), and comparing that label to one raw mapping row
        # would hide the very target the user selected.
        if params[:target_mapping_id].present?
          selected_id = params[:target_mapping_id].to_s
          return mappings.select { |mapping| mapping[:target_mapping_id].to_s == selected_id }
        end

        mappings.select do |mapping|
          filter_matches?(mapping[:month], params[:month]) &&
            filter_matches?(mapping[:main_activity_type], params[:main_activity_type]) &&
            fco_filter_matches?(mapping) &&
            filter_matches?(mapping[:ics], params[:ics].presence || params[:ics_name]) &&
            filter_matches?(mapping[:village], params[:village].presence || params[:village_name]) &&
            filter_matches?(mapping[:main_activity], params[:main_activity]) &&
            filter_matches?(mapping[:sub_activity], params[:sub_activity])
        end
      end

      def farmer_lists_for(mappings)
        completed_farmer_ids = mappings.flat_map { |mapping| Array(mapping[:completed_farmer_ids]) }.map(&:to_s).uniq
        farmers = mappings
          .flat_map { |mapping| Array(mapping[:farmers]) }
          .uniq { |farmer| farmer[:id].to_s }
        completed_ids = completed_farmer_ids.to_set
        available_farmers = farmers.reject { |farmer| completed_ids.include?(farmer[:id].to_s) }
        [farmers, available_farmers, completed_farmer_ids]
      end

      def fco_filter_matches?(mapping)
        selected_id = params[:fco_id].presence || params[:fpo_id]
        selected_name = params[:fco_name].presence || params[:fpo_name].presence || params[:fco].presence || params[:fpo]
        filter_matches?(mapping[:fco_id], selected_id) && filter_matches?(mapping[:fco_name], selected_name)
      end

      def filter_matches?(actual, selected)
        selected.blank? || actual.to_s.strip.casecmp(selected.to_s.strip).zero?
      end

      def option_values(mappings, key)
        mappings.filter_map { |mapping| mapping[key].presence }.uniq.sort
      end

      def named_options(mappings, id_key, name_key)
        mappings.filter_map do |mapping|
          id = mapping[id_key].presence
          name = mapping[name_key].presence
          next if id.blank? && name.blank?

          { id: id, name: name || id }
        end.uniq { |option| [option[:id].to_s, option[:name].to_s] }
      end

      def form_filter_payload
        {
          month: params[:month],
          main_activity_type: params[:main_activity_type],
          fco_id: params[:fco_id].presence || params[:fpo_id],
          fco_name: params[:fco_name].presence || params[:fpo_name].presence || params[:fco].presence || params[:fpo],
          ics: params[:ics].presence || params[:ics_name],
          village: params[:village].presence || params[:village_name],
          main_activity: params[:main_activity],
          sub_activity: params[:sub_activity]
        }
      end

      def training_photo_paths(record)
        %w[
          training_photo_upload_with_geo_tag
          photo_front_view
          photo_back_view
          photo_close_up_view
          photo_long_shot
        ].flat_map { |key| Array(record.data[key]) }.compact_blank.uniq
      end
    end
  end
end
