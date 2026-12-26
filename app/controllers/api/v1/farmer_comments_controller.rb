module Api
  module V1
    # The farmer app's public section, like YouTube comments: farmers' chat
    # questions (and the answers) that a moderator has made public from the
    # web Farmer Chatroom. Farmers still ask through the chat; this is the
    # read side. Optionally only the posts about one video, news item or FAQ.
    class FarmerCommentsController < FarmerFeedController
      PAGE_SIZE = 30
      CONTEXT_MODELS = { "video" => FarmerVideo, "news" => FarmerNewsItem, "faq" => FarmerFaq }.freeze

      before_action :load_farmer
      after_action { response.headers["Cache-Control"] = "private, no-store" }
      rescue_from ActiveRecord::RecordNotFound do
        render json: { success: false, message: "Post or content not found." }, status: :not_found
      end

      # Newest posts first, each with its public replies oldest first.
      def index
        type, content = context
        posts = public_posts.top_level.for_context(type, content&.id)
        posts = posts.where("farmer_comments.id < ?", params[:before_id].to_i) if params[:before_id].present?
        posts = posts.with_attached_voice.with_attached_photos.order(id: :desc).limit(PAGE_SIZE).to_a
        replies = public_posts.where(parent_id: posts.map(&:id)).with_attached_voice.with_attached_photos.order(:id).group_by(&:parent_id)

        render json: {
          success: true, blocked: FarmerCommentBlock.blocked?(@login.id), context_type: type, context_id: content&.id,
          comments: posts.map { |post| payload(post, replies.fetch(post.id, [])) },
          next_before_id: posts.size == PAGE_SIZE ? posts.last.id : nil
        }
      end

      def voice
        post = public_posts.find(params[:id])
        return head :not_found unless post.voice.attached?

        send_file_inline(post.voice)
      end

      def photo
        post = public_posts.find(params[:id])
        send_file_inline(post.photos.find(params[:photo_id]))
      end

      private

      def load_farmer
        @login = authenticate_farmer!
      end

      def public_posts
        FarmerComment.kept.visible_to_public
      end

      # [type, record] for video_id / news_id / faq_id, else every post.
      def context
        CONTEXT_MODELS.each do |type, model|
          id = params["#{type}_id"]
          next if id.blank?

          visible = model == FarmerFaq ? model.active.for_state(@login.state_id) : model.active.for_location(@login)
          return [type, visible.find(id)]
        end
        [nil, nil]
      end

      def send_file_inline(file)
        response.headers["X-Content-Type-Options"] = "nosniff"
        send_data file.download, type: file.content_type, filename: file.filename.to_s, disposition: "inline"
      end

      def payload(post, replies)
        {
          id: post.id, parent_id: post.parent_id, author_type: post.author_type,
          author_name: post.author_type == "staff" ? "ASA Support" : post.author_name,
          body: post.body,
          voice_url: post.voice.attached? ? api_v1_farmer_comment_voice_url(post) : nil,
          photo_urls: post.photos.map { |photo| api_v1_farmer_comment_photo_url(post, photo_id: photo.id) },
          mine: post.farmer_app_login_id.present? && post.farmer_app_login_id == @login.id,
          context_type: post.context_type, context_id: post.context_id, context_title: post.context_title,
          created_at: post.created_at,
          replies: replies.map { |reply| payload(reply, []).except(:replies) }
        }
      end
    end
  end
end
