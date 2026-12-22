module Api
  module V1
    class FarmerSupportController < FarmerFeedController
      before_action :load_farmer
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
        render json: { success: true, chatrooms: rooms.map { |room| room_payload(room) }, next_before_id: rooms.last&.id }
      end

      def create
        source = query_source
        room = FarmerChatroom.new(farmer_app_login: @login, state_id: @login.state_id.presence,
          state_name: @login.state_name, subject: support_input[:subject].to_s.strip.presence || support_input[:title].to_s.strip.presence || source&.title,
          source_type: source.is_a?(FarmerFaq) ? "faq" : (source ? "video" : nil),
          source_id: source&.id, source_title: source&.title)
        # The app opens a conversation first (title/content only), then posts
        # its question to /messages. Never invent an initial farmer message.
        if message_supplied?
          room.messages.build(sender_type: "farmer", sender_name: @login.full_name.presence || "Farmer", body: message_body, uploads: message_uploads)
        end
        room.save!
        render json: { success: true, chatroom: room_payload(room) }, status: :created
      end

      def show
        room = own_rooms.find(params[:id])
        messages = room.messages.with_attached_attachments
        messages = messages.where("id > ?", params[:after_id].to_i) if params[:after_id].present?
        messages = messages.limit(100).to_a
        render json: { success: true, chatroom: room_payload(room), messages: messages.map { |message|
          message_payload(message)
        }, next_after_id: messages.last&.id }
      end

      def reply
        room = own_rooms.find(params[:id])
        room.with_lock do
          if room.status == "Closed"
            return render json: { success: false, message: "This conversation is closed." }, status: :unprocessable_entity
          end
          message = room.messages.create!(sender_type: "farmer", sender_name: @login.full_name.presence || "Farmer", body: message_body, uploads: message_uploads)
          render json: { success: true, message: message_payload(message) }, status: :created
        end
      end

      def attachment
        room = own_rooms.find(params[:id])
        message = room.messages.find(params[:message_id])
        file = message.attachments.find(params[:attachment_id])
        response.headers["Cache-Control"] = "private, no-store"
        response.headers["X-Content-Type-Options"] = "nosniff"
        send_data file.download, type: file.content_type, filename: file.filename.to_s, disposition: "inline"
      end

      private

      def support_input
        @support_input ||= begin
          keys = %i[subject title body message question faq_id video_id image audio voice attachment]
          nested = params[:farmer_support]
          values = nested.is_a?(ActionController::Parameters) ? nested.permit(*keys, attachments: []) : ActionController::Parameters.new.permit!
          values.merge(params.permit(*keys, attachments: []))
        end
      end

      def message_supplied?
        %i[body message question image audio voice attachment attachments].any? { |key| support_input.key?(key) }
      end

      def message_uploads
        Array(support_input[:attachments]) + %i[image audio voice attachment].filter_map { |key| support_input[key].presence }
      end

      def message_payload(message)
        message.slice(:id, :sender_type, :sender_name, :body, :created_at).merge("attachments" => message.attachments.map { |file|
          { id: file.id, kind: message.attachment_kind(file), filename: file.filename.to_s,
            content_type: file.content_type, byte_size: file.byte_size,
            url: api_v1_farmer_chat_attachment_url(id: message.farmer_chatroom_id, message_id: message.id, attachment_id: file.id) }
        })
      end

      def message_body
        %i[body message question].filter_map { |key| support_input[key].to_s.strip.presence }.first.to_s
      end

      def query_source
        if support_input[:faq_id].present?
          FarmerFaq.active.for_state(@login.state_id).where("published_at <= ?", Time.current).find(support_input[:faq_id])
        elsif support_input[:video_id].present?
          FarmerVideo.active.for_state(@login.state_id).where("published_at <= ?", Time.current).find(support_input[:video_id])
        end
      end

      def load_farmer
        @login = authenticate_farmer!
      end

      def own_rooms
        FarmerChatroom.where(farmer_app_login_id: @login.id)
      end

      def room_payload(room)
        room.slice(:id, :subject, :state_id, :state_name, :status, :source_type, :source_id,
          :source_title, :last_sender_type, :last_message_preview, :created_at, :updated_at)
          .merge("reply_pending" => room.reply_pending?)
      end
    end
  end
end
