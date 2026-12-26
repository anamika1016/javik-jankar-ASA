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
      rescue_from ActiveRecord::RecordInvalid do |error|
        errors = error.record.errors.full_messages
        render json: { success: false, message: errors.to_sentence, errors: errors }, status: :unprocessable_entity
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

      # A comment or question from the app (text, voice or photo). It goes into
      # the farmer's support chat, private, with the video/FAQ it is about;
      # a moderator answers it there and can make it public.
      def create
        if FarmerCommentBlock.blocked?(@login.id)
          return render json: { success: false, error: "blocked", message: "Aapko comment karne se rok diya gaya hai." }, status: :forbidden
        end

        type, content = context
        parent = params[:parent_id].present? ? public_posts.top_level.find(params[:parent_id]) : nil
        if parent && content.nil? && CONTEXT_MODELS.key?(parent.context_type)
          type = parent.context_type
          content = CONTEXT_MODELS[type].find_by(id: parent.context_id)
        end
        source = content if %w[video faq].include?(type)
        body = %i[body text comment message question].filter_map { |key| params[key].is_a?(String) ? params[key].strip.presence : nil }.first.to_s
        body = "Reply to \"#{parent.body.to_s.truncate(60)}\": #{body}".strip if parent

        message = nil
        @login.with_lock do
          room = FarmerChatroom.find_by(farmer_app_login_id: @login.id) ||
            FarmerChatroom.new(farmer_app_login: @login, state_id: @login.state_id.presence, state_name: @login.state_name,
              subject: content&.title.presence || "Comment")
          room.status = "Open"
          room.save!
          message = room.messages.create!(sender_type: "farmer", sender_name: @login.full_name.presence || "Farmer",
            body: body, uploads: uploads, topic: content&.title,
            source_type: source ? type : nil, source_id: source&.id, source_title: source&.title)
        end

        render json: { success: true, message: "Comment bhej diya gaya. Moderator ke public karne tak ye sirf aapko dikhega.",
          comment: pending_payload(message, type, content) }, status: :created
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

      UPLOAD_KEYS = %i[voice voice_note voice_file audio audio_file image image_file attachment file].freeze

      def uploads
        %i[attachments files images].flat_map { |key| Array(params[key]) } + UPLOAD_KEYS.filter_map { |key| params[key].presence }
      end

      def pending_payload(message, type, content)
        files = message.attachments.map do |file|
          { kind: message.attachment_kind(file), url: api_v1_farmer_chat_attachment_url(id: message.farmer_chatroom_id, message_id: message.id, attachment_id: file.id) }
        end
        {
          id: message.id, chat_message_id: message.id, parent_id: nil, author_type: "farmer", author_name: message.sender_name,
          body: message.body, voice_url: files.find { |file| file[:kind] == "audio" }&.dig(:url),
          photo_urls: files.select { |file| file[:kind] == "image" }.map { |file| file[:url] },
          visibility: "private", status: "Private (pending review)", mine: true,
          context_type: type, context_id: content&.id, context_title: content&.title, created_at: message.created_at, replies: []
        }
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
