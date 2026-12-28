module Api
  module V1
    class FarmerSupportController < FarmerFeedController
      before_action :load_farmer
      after_action :disable_chat_caching
      rescue_from ActiveRecord::RecordNotFound do
        render json: { success: false, message: "Conversation or content not found." }, status: :not_found
      end
      rescue_from ActiveRecord::RecordInvalid do |error|
        errors = error.record.errors.full_messages
        if error.record.is_a?(FarmerChatroom)
          errors = errors.reject { |message| message == "Messages is invalid" }
          errors.concat(error.record.messages.flat_map { |message| message.errors.full_messages })
        end
        render json: { success: false, message: errors.to_sentence, errors: errors }, status: :unprocessable_entity
      end

      def faqs
        items = FarmerFaq.active.for_state(@login.state_id).where("published_at <= ?", Time.current)
        items = items.where("id < ?", params[:before_id].to_i) if params[:before_id].present?
        items = items.order(id: :desc).limit(50).to_a
        render json: { success: true, state_id: @login.state_id, faqs: items.map { |item|
          { id: item.id, question: item.title, answer: item.answer, state_id: item.state_id,
            state: item.state_label, for_all_states: item.all_states? }
        }, next_before_id: items.last&.id }
      end

      def index
        rooms = own_rooms.order(id: :desc)
        rooms = rooms.where("id < ?", params[:before_id].to_i) if params[:before_id].present?
        rooms = rooms.limit(50).to_a
        render json: { success: true, chatrooms: rooms.map { |room| room_payload(room) },
          unread_replies_count: rooms.sum(&:unread_replies_count), next_before_id: rooms.last&.id }
      end

      def create
        return render_blocked if message_supplied? && blocked?

        source = query_source
        room = nil
        saved_message = nil
        # Serialize opening a chat on the farmer row, including simultaneous
        # app requests. The unique database index is the final safeguard.
        @login.with_lock do
          room = own_rooms.first || FarmerChatroom.new(farmer_app_login: @login,
            state_id: @login.state_id.presence, state_name: @login.state_name,
            subject: support_input[:subject].to_s.strip.presence || support_input[:title].to_s.strip.presence || source&.title,
            source_type: source.is_a?(FarmerFaq) ? "faq" : (source ? "video" : nil),
            source_id: source&.id, source_title: source&.title)
          room.status = "Open"
          room.save!
          if message_supplied?
            saved_message = room.messages.create!(message_attributes(source))
          end
        end
        render json: { success: true, chatroom: room_payload(room.reload),
          message: saved_message && message_payload(saved_message) }, status: :created
      end

      def current
        room = own_rooms.first
        return render json: { success: true, chatroom: nil, messages: [] } unless room

        render_timeline(room)
      end

      def show
        render_timeline(find_own_room)
      end

      def render_timeline(room)
        messages = room.messages.with_attached_attachments.includes(:deletion, :edits, reply_to: [:deletion, { attachments_attachments: :blob }])
        if params[:after_id].present?
          messages = messages.where("id > ?", params[:after_id].to_i).limit(100).to_a
        else
          messages = messages.where("id < ?", params[:before_id].to_i) if params[:before_id].present?
          messages = messages.reorder(id: :desc).limit(100).to_a.reverse
        end
        if messages.any?
          room.with_lock do
            unread = room.messages.where(sender_type: "staff").where("id > ?", messages.last.id).count
            room.update_columns(unread_replies_count: unread) if unread < room.unread_replies_count
          end
        end
        render json: { success: true, chatroom: room_payload(room), blocked: blocked?,
          # Messages deleted for everyone (latest 200), so an open chat can
          # replace ones it already shows.
          deleted_message_ids: FarmerChatMessageDeletion.where(farmer_chatroom_id: room.id).order(id: :desc).limit(200).pluck(:farmer_chat_message_id),
          # Messages edited (latest 200) with their current text, so an open
          # chat can update ones it already shows.
          edited_messages: edited_messages_for(room),
          messages: messages.map { |message| message_payload(message) },
          next_after_id: messages.last&.id || params[:after_id]&.to_i, next_before_id: messages.first&.id }
      end
      private :render_timeline

      def reply
        return render_blocked if blocked?

        room = find_own_room
        room.with_lock do
          if room.status == "Closed"
            return render json: { success: false, message: "This conversation is closed." }, status: :unprocessable_entity
          end
          message = room.messages.create!(message_attributes(query_source))
          render json: { success: true, message: message_payload(message) }, status: :created
        end
      end

      # Delete for everyone: a farmer can delete their own messages.
      def destroy_message
        room = find_own_room
        message = room.messages.find(params[:message_id])
        unless message.sender_type == "farmer"
          return render json: { success: false, message: "Aap sirf apna bheja hua message delete kar sakte hain." }, status: :forbidden
        end

        message.delete_for_everyone!(by_type: "farmer", by_name: @login.full_name)
        render json: { success: true, message: message_payload(message.reload) }
      end

      # Edit: a farmer can change the text of their own message.
      def update_message
        return render_blocked if blocked?

        room = find_own_room
        message = room.messages.find(params[:message_id])
        unless message.sender_type == "farmer"
          return render json: { success: false, message: "Aap sirf apna bheja hua message edit kar sakte hain." }, status: :forbidden
        end

        text = %i[body text message].filter_map { |key| params[key].is_a?(String) ? params[key] : nil }.first
        message.edit_body!(text, by_type: "farmer", by_name: @login.full_name)
        render json: { success: true, message: message_payload(message.reload) }
      end

      def attachment
        room = find_own_room
        message = room.messages.find(params[:message_id])
        file = message.attachments.find(params[:attachment_id])
        response.headers["Cache-Control"] = "private, no-store"
        response.headers["X-Content-Type-Options"] = "nosniff"
        send_data file.download, type: file.content_type, filename: file.filename.to_s, disposition: "inline"
      end

      private

      # A moderator can block a farmer from sending messages; they can still
      # read their chat.
      def edited_messages_for(room)
        ids = FarmerChatMessageEdit.where(farmer_chatroom_id: room.id).order(id: :desc).limit(200).pluck(:farmer_chat_message_id).uniq
        return [] if ids.empty?

        edited_at = FarmerChatMessageEdit.where(farmer_chat_message_id: ids).group(:farmer_chat_message_id).maximum(:created_at)
        room.messages.where(id: ids).reject(&:deleted?).map { |message| { id: message.id, body: message.body, edited_at: edited_at[message.id] } }
      end

      def blocked?
        @blocked = FarmerCommentBlock.blocked?(@login.id) if @blocked.nil?
        @blocked
      end

      def render_blocked
        render json: { success: false, error: "blocked", message: "Aapko message bhejne se rok diya gaya hai." }, status: :forbidden
      end

      def disable_chat_caching
        response.headers["Cache-Control"] = "private, no-store"
      end

      def support_input
        @support_input ||= begin
          keys = %i[subject title body text message question faq_id video_id reply_to_id reply_to_message_id image image_file audio audio_file voice voice_note voice_file attachment file media_url image_url audio_url message_type type]
          array_keys = { attachments: [], files: [], images: [] }
          values = ActionController::Parameters.new.permit!
          %i[farmer_support chat_message message].each do |key|
            nested = params[key]
            values = values.merge(nested.permit(*keys, **array_keys)) if nested.is_a?(ActionController::Parameters)
          end
          root = params.permit(*keys, **array_keys)
          root.delete(:message) if params[:message].is_a?(ActionController::Parameters)
          values.merge(root)
        end
      end

      def message_attributes(source = nil)
        { sender_type: "farmer", sender_name: @login.full_name.presence || "Farmer",
          body: message_body, uploads: message_uploads,
          expected_attachment_kind: support_input[:message_type].presence || support_input[:type],
          topic: support_input[:subject].to_s.strip.presence || support_input[:title].to_s.strip.presence || source&.title,
          source_type: source.is_a?(FarmerFaq) ? "faq" : (source ? "video" : nil),
          source_id: source&.id, source_title: source&.title,
          reply_to_id: support_input[:reply_to_id].presence || support_input[:reply_to_message_id].presence }
      end

      def message_supplied?
        (support_input.keys.map(&:to_sym) & %i[body text message question image image_file audio audio_file voice voice_note voice_file attachment file attachments files images media_url image_url audio_url message_type type]).any?
      end

      def message_uploads
        %i[attachments files images].flat_map { |key| Array(support_input[key]) } +
          %i[image image_file audio audio_file voice voice_note voice_file attachment file media_url image_url audio_url].filter_map { |key| support_input[key].presence }
      end

      def message_payload(message)
        if message.deleted?
          return message.slice(:id, :sender_type, :sender_name, :topic, :source_type, :source_id, :source_title, :created_at).merge(
            "reply_to" => nil, "body" => FarmerChatMessage::DELETED_TEXT, "deleted" => true, "deleted_by" => message.deletion.deleted_by_type,
            "attachments" => [], "image_url" => nil, "audio_url" => nil)
        end

        files = message.attachments.map { |file|
          { id: file.id, kind: message.attachment_kind(file), filename: file.filename.to_s,
            content_type: file.content_type, byte_size: file.byte_size,
            url: api_v1_farmer_chat_attachment_url(id: message.farmer_chatroom_id, message_id: message.id, attachment_id: file.id) }
        }
        message.slice(:id, :sender_type, :sender_name, :body, :topic, :source_type, :source_id, :source_title, :created_at).merge(
          "reply_to" => message.reply_to&.quote_payload,
          "attachments" => files, "image_url" => files.find { |file| file[:kind] == "image" }&.dig(:url),
          "audio_url" => files.find { |file| file[:kind] == "audio" }&.dig(:url), "deleted" => false,
          "edited" => message.edited?, "edited_at" => message.edited_at)
      end

      def message_body
        %i[body text message question].filter_map { |key| support_input[key].to_s.strip.presence }.first.to_s
      end

      def query_source
        if support_input[:faq_id].present?
          FarmerFaq.active.for_state(@login.state_id).where("published_at <= ?", Time.current).find(support_input[:faq_id])
        elsif support_input[:video_id].present?
          FarmerVideo.active.for_location(@login).where("published_at <= ?", Time.current).find(support_input[:video_id])
        end
      end

      def load_farmer
        @login = authenticate_farmer!
      end

      def find_own_room
        FarmerChatroom.resolve(params[:id], scope: own_rooms)
      end

      def own_rooms
        FarmerChatroom.where(farmer_app_login_id: @login.id)
      end

      def room_payload(room)
        room.slice(:id, :subject, :state_id, :state_name, :status, :source_type, :source_id,
          :source_title, :last_sender_type, :last_message_preview, :pending_messages_count, :unread_replies_count, :created_at, :updated_at)
          .merge("reply_pending" => room.reply_pending?)
      end
    end
  end
end
