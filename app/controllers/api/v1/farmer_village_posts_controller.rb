module Api
  module V1
    class FarmerVillagePostsController < FarmerFeedController
      before_action :load_farmer

      def index
        render_feed
      end

      def warnings_events
        render_feed(%w[warning event update news])
      end

      def pest_disease
        render_feed(nil, %w[pest disease])
      end

      private
      def render_feed(types = nil, categories = nil)
        posts = FarmerVillagePost.published.where(is_active: true).newest
        unless params[:all].present?
          posts = posts.where(
            "(state_id IS NULL OR state_id = ?) AND (district_name IS NULL OR lower(district_name) = lower(?)) AND (block_name IS NULL OR lower(block_name) = lower(?)) AND (village_name IS NULL OR lower(village_name) = lower(?)) AND (fco_name IS NULL OR lower(fco_name) = lower(?)) AND (to_name IS NULL OR lower(to_name) = lower(?))",
            @login.state_id, @login.district_name, @login.block_name, @login.village_name, @login.fco_name, @login.to_name
          )
        end
        posts = posts.where(village_id: params[:village_id]) if params[:village_id].present?
        posts = posts.where(content_type: params[:content_type]) if FarmerVillagePost::CONTENT_TYPES.include?(params[:content_type])
        posts = posts.where(content_type: types) if types
        posts = posts.where(category: categories) if categories
        posts = posts.limit(50)
        render json: { success: true, village_id: params[:village_id], posts: posts.map { |post| payload(post) } }
      end

      def create
        post = FarmerVillagePost.new(post_params.merge(status: "published", created_by_id: @login.id, created_by_type: "FarmerAppLogin"))
        if post.save
          render json: { success: true, post: payload(post) }, status: :created
        else
          render json: { success: false, errors: post.errors.full_messages }, status: :unprocessable_entity
        end
      end

      def load_farmer = @login = authenticate_farmer!
      def post_params
        params.permit(:target_level, :state_id, :state_name, :district_id, :district_name, :block_id, :block_name, :gram_panchayat_name, :village_id, :village_name, :fco_name, :to_name, :category, :crop_name, :pest_name, :disease_name, :symptoms, :prevention, :treatment, :recommended_action, :severity, :affected_stage, :valid_until, :description, :content, :image_url, :published_at, :is_active, :content_type, :event_date, :post_type, :title, :body, :event_at, :location)
      end
      def payload(post)
        post.as_json(only: %i[id title description content content_type published_at is_active image_url event_date state_id district_id block_id village_id state_name district_name block_name gram_panchayat_name village_name fco_name to_name category crop_name pest_name disease_name symptoms prevention treatment recommended_action severity affected_stage valid_until status created_at])
      end
    end
  end
end
