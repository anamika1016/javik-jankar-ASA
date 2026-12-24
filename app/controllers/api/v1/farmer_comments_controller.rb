module Api
  module V1
    # The farmer app's comment section, like YouTube comments: a general wall
    # or the comments under one video, news item or FAQ. A farmer's comment or
    # reply stays private (only they and the moderators see it) until a
    # moderator makes it public. Blocked farmers can read but not post.
    class FarmerCommentsController < FarmerFeedController
      PAGE_SIZE = 30
      CONTEXT_MODELS = { "video" => FarmerVideo, "news" => FarmerNewsItem, "faq" => FarmerFaq }.freeze

      before_action :load_farmer
      after_action { response.headers["Cache-Control"] = "private, no-store" }
      rescue_from ActiveRecord::RecordNotFound do
        render json: { success: false, message: "Comment or content not found." }, status: :not_found
      end
      rescue_from ActiveRecord::RecordInvalid do |error|
        errors = error.record.errors.full_messages
        render json: { success: false, message: errors.to_sentence, errors: errors }, status: :unprocessable_entity
      end

      # Newest comments first, each with its replies oldest first.
      def index
        type, content = context
        comments = visible.top_level.for_context(type, content&.id)
        comments = comments.where("farmer_comments.id < ?", params[:before_id].to_i) if params[:before_id].present?
        comments = comments.with_attached_voice.order(id: :desc).limit(PAGE_SIZE).to_a
        replies = visible.where(parent_id: comments.map(&:id)).with_attached_voice.order(:id).group_by(&:parent_id)

        render json: {
          success: true, blocked: blocked?, context_type: type, context_id: content&.id,
          comments: comments.map { |comment| payload(comment, replies.fetch(comment.id, [])) },
          next_before_id: comments.size == PAGE_SIZE ? comments.last.id : nil
        }
      end

      def create
        if blocked?
          return render json: { success: false, error: "blocked", message: "Aapko comment karne se rok diya gaya hai." }, status: :forbidden
        end

        parent = params[:parent_id].present? ? visible.top_level.find(params[:parent_id]) : nil
        type, content = parent ? [parent.context_type, nil] : context
        comment = FarmerComment.new(
          farmer_app_login_id: @login.id,
          thread_farmer_app_login_id: parent ? parent.thread_farmer_app_login_id : @login.id,
          parent: parent, author_type: "farmer", author_name: @login.full_name.presence || "Farmer",
          context_type: type, context_id: parent ? parent.context_id : content&.id,
          context_title: parent ? parent.context_title : content&.title,
          body: input(:body, :text, :comment, :message).to_s.strip, visibility: "private",
          voice_upload: params[:voice].presence || params[:voice_note].presence || params[:audio].presence
        )
        comment.save!
        render json: { success: true, message: "Comment bhej diya gaya. Moderator ke public karne tak ye sirf aapko dikhega.",
          comment: payload(comment, []) }, status: :created
      end

      def voice
        comment = visible.find(params[:id])
        return head :not_found unless comment.voice.attached?

        response.headers["X-Content-Type-Options"] = "nosniff"
        send_data comment.voice.download, type: comment.voice.content_type, filename: comment.voice.filename.to_s, disposition: "inline"
      end

      private

      def load_farmer
        @login = authenticate_farmer!
      end

      def visible
        FarmerComment.kept.visible_to_farmer(@login.id)
      end

      def blocked?
        @blocked = FarmerCommentBlock.blocked?(@login.id) if @blocked.nil?
        @blocked
      end

      # [type, record] for video_id / news_id / faq_id, else the general wall.
      def context
        CONTEXT_MODELS.each do |type, model|
          id = params["#{type}_id"]
          next if id.blank?

          return [type, model.active.for_state(@login.state_id).find(id)]
        end
        [nil, nil]
      end

      def input(*keys)
        keys.each do |key|
          value = params[key]
          return value if value.is_a?(String) && value.strip.present?
        end
        nil
      end

      def payload(comment, replies)
        {
          id: comment.id, parent_id: comment.parent_id, author_type: comment.author_type,
          author_name: comment.author_name, body: comment.body,
          voice_url: comment.voice.attached? ? api_v1_farmer_comment_voice_url(comment) : nil,
          visibility: comment.visibility, status: comment.status_label,
          mine: comment.farmer_app_login_id == @login.id,
          context_type: comment.context_type, context_id: comment.context_id, context_title: comment.context_title,
          created_at: comment.created_at,
          replies: replies.map { |reply| payload(reply, []).except(:replies) }
        }
      end
    end
  end
end
