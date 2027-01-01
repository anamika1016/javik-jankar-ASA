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
          comments_count: posts.size,
          next_before_id: posts.size == PAGE_SIZE ? posts.last.id : nil
        }
      end

      # Comments are independent from Farmer Chatroom. They have their own
      # timeline and never become chat messages.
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

        comment = FarmerComment.new(farmer_app_login: @login, parent: parent,
          thread_farmer_app_login_id: @login.id, author_type: "farmer",
          author_name: @login.full_name.presence || "Farmer", body: body,
          visibility: "private", context_type: type, context_id: content&.id,
          context_title: content&.title)
        attach_comment_uploads(comment)
        comment.save!

        render json: { success: true, message: "Comment bhej diya gaya. Moderator ke public karne tak ye sirf aapko dikhega.",
          comment: pending_comment_payload(comment, type, content) }, status: :created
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

      # Fetch one comment after an edit/delete action or when opening a thread.
      def show
        comment = FarmerComment.kept.visible_to_farmer(@login.id).find(params[:id])
        replies = public_posts.where(parent_id: comment.id).order(:id)
        render json: { success: true, comment: payload(comment, replies) }
      end

      # A farmer can remove only their own comments. Deleting the linked chat
      # message also removes its voice/photo attachments and public post.
      def destroy
        verify_video_context! if params[:video_id].present?
        message = own_comment_message(params[:id])
        delete_message!(message)
        render json: { success: true, message: "Comment delete kar diya gaya.", id: message.id }
      end

      def destroy_all
        messages = FarmerChatMessage.joins(:farmer_chatroom).where(farmer_chatrooms: { farmer_app_login_id: @login.id }, sender_type: "farmer").where.not(id: FarmerChatMessageDeletion.select(:farmer_chat_message_id)).order(:id).to_a
        messages.each { |message| delete_message!(message) }
        render json: { success: true, message: "Aapke sabhi comments delete kar diye gaye.", deleted_count: messages.size }
      end

      def update
        comment = FarmerComment.kept.where(farmer_app_login_id: @login.id, author_type: "farmer").find(params[:id])
        verify_video_context!(comment) if params[:video_id].present?
        body = params[:body].to_s.strip
        return render json: { success: false, message: "Comment खाली नहीं हो सकता." }, status: :unprocessable_entity if body.blank?

        comment.update!(body: body)
        comment.farmer_chat_message&.update!(body: body)
        render json: { success: true, message: "Comment update कर दिया गया.", comment: payload(comment, []) }
      end

      private

      def verify_video_context!(comment = nil)
        video = FarmerVideo.find(params[:video_id])
        comment ||= FarmerComment.kept.where(farmer_app_login_id: @login.id).find_by(id: params[:id]) ||
          FarmerComment.kept.where(farmer_app_login_id: @login.id).find_by!(farmer_chat_message_id: params[:id])
        raise ActiveRecord::RecordNotFound unless comment.context_type == "video" && comment.context_id == video.id
      end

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

          # The feed already decides which videos/news/FAQs the farmer may
          # open. Public comments are global, like Google reviews: once a
          # content item is public, its public comments must not be filtered
          # again by the commenter's state/location.
          return [type, model.find(id)]
        end
        [nil, nil]
      end

      UPLOAD_KEYS = %i[voice voice_note voice_file audio audio_file image image_file attachment file].freeze

      def uploads
        %i[attachments files images].flat_map { |key| Array(params[key]) } + UPLOAD_KEYS.filter_map { |key| params[key].presence }
      end

      def attach_comment_uploads(comment)
        uploads.each do |file|
          next unless file.respond_to?(:content_type)
          if FarmerChatMessage::IMAGE_TYPES.include?(file.content_type)
            comment.photos.attach(file)
          elsif FarmerChatMessage::AUDIO_TYPES.include?(file.content_type)
            comment.voice.attach(file)
          end
        end
      end

      def pending_comment_payload(comment, type, content)
        payload(comment, []).merge(visibility: "private", status: "Private (pending review)", mine: true,
          context_type: type, context_id: content&.id, context_title: content&.title)
      end

      def pending_payload(message, type, content)
        files = message.attachments.map do |file|
          { kind: message.attachment_kind(file), url: api_v1_farmer_chat_attachment_url(id: message.farmer_chatroom_id, message_id: message.id, attachment_id: file.id) }
        end
        {
          id: message.id, chat_message_id: message.id, parent_id: nil, author_type: "farmer", author_name: message.sender_name,
          body: message.body, voice_url: files.find { |file| file[:kind] == "audio" }&.dig(:url),
          audio_url: files.find { |file| file[:kind] == "audio" }&.dig(:url),
          photo_urls: files.select { |file| file[:kind] == "image" }.map { |file| file[:url] },
          image_url: files.find { |file| file[:kind] == "image" }&.dig(:url),
          visibility: "private", status: "Private (pending review)", mine: true,
          context_type: type, context_id: content&.id, context_title: content&.title, created_at: message.created_at, replies: []
        }
      end

      def send_file_inline(file)
        response.headers["X-Content-Type-Options"] = "nosniff"
        send_data file.download, type: file.content_type, filename: file.filename.to_s, disposition: "inline"
      end

      def own_comment_message(id)
        FarmerChatMessage.joins(:farmer_chatroom).where(farmer_chatrooms: { farmer_app_login_id: @login.id }, sender_type: "farmer").find_by(id: id) ||
          FarmerComment.where(farmer_app_login_id: @login.id).kept.find(id).farmer_chat_message
      end

      def delete_message!(message)
        message.delete_for_everyone!(by_type: "farmer", by_name: @login.full_name)
      end

      def mirror_private_comment!(message, type, content, parent: nil)
        return if FarmerComment.exists?(farmer_chat_message_id: message.id)

        comment = FarmerComment.new(
          farmer_chat_message: message, farmer_app_login: @login, parent: parent,
          thread_farmer_app_login_id: @login.id, author_type: "farmer",
          author_name: message.sender_name, body: message.body,
          visibility: "private", context_type: type, context_id: content&.id,
          context_title: content&.title
        )
        message.attachments.each do |file|
          if FarmerChatMessage::IMAGE_TYPES.include?(file.content_type)
            comment.photos.attach(file.blob)
          elsif !comment.voice.attached?
            comment.voice.attach(file.blob)
          end
        end
        comment.save!
      end

      def sync_private_comments!
        room = FarmerChatroom.find_by(farmer_app_login_id: @login.id)
        return unless room

        room.messages.where(sender_type: "farmer").find_each do |message|
          next if FarmerComment.exists?(farmer_chat_message_id: message.id)
          type = message.source_type.presence_in(CONTEXT_MODELS.keys)
          content = type ? CONTEXT_MODELS[type].find_by(id: message.source_id) : nil
          mirror_private_comment!(message, type, content)
        end
      end

      # Older staff replies were saved in chat but not mirrored into the
      # comments feed. Reconcile that once when the farmer opens the feed.
      def sync_farmer_chat_replies!
        room = FarmerChatroom.find_by(farmer_app_login_id: @login.id)
        return unless room

        last_farmer = nil
        room.messages.order(:id).each do |message|
          if message.sender_type == "farmer"
            last_farmer = message
          elsif last_farmer && !FarmerComment.exists?(farmer_chat_message_id: message.id)
            FarmerComment.publish_chat_message!(last_farmer, by: "ASA Support") unless FarmerComment.exists?(farmer_chat_message_id: last_farmer.id)
            FarmerComment.publish_chat_message!(message, by: "ASA Support")
          end
        end
      rescue ArgumentError, ActiveRecord::RecordInvalid => error
        Rails.logger.warn("Farmer app chat sync skipped: #{error.message}")
      end

      def payload(post, replies)
        {
          id: post.id, parent_id: post.parent_id, author_type: post.author_type,
          author_name: post.author_type == "staff" ? "ASA Support" : post.author_name,
          body: post.body,
          voice_url: post.voice.attached? ? api_v1_farmer_comment_voice_url(post) : nil,
          audio_url: post.voice.attached? ? api_v1_farmer_comment_voice_url(post) : nil,
          photo_urls: post.photos.map { |photo| api_v1_farmer_comment_photo_url(post, photo_id: photo.id) },
          image_url: post.photos.first ? api_v1_farmer_comment_photo_url(post, photo_id: post.photos.first.id) : nil,
          mine: post.farmer_app_login_id.present? && post.farmer_app_login_id == @login.id,
          context_type: post.context_type, context_id: post.context_id, context_title: post.context_title,
          visibility: post.visibility, status: "Public", public: true,
          published_by: post.published_by,
          created_at: post.created_at,
          replies: replies.map { |reply| payload(reply, []).except(:replies) }
        }
      end
    end
  end
end
