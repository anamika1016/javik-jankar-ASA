module Api
  module V1
    class FarmerSupportController < FarmerFeedController
      before_action :load_farmer
      rescue_from ActiveRecord::RecordNotFound do
        render json: { success: false, message: "Conversation or content not found." }, status: :not_found
      end
      rescue_from ActiveRecord::RecordInvalid do |error|
        render json: { success: false, errors: error.record.errors.full_messages }, status: :unprocessable_entity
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
          state_name: @login.state_name, subject: params[:subject].to_s.strip.presence || source&.title,
          source_type: source.is_a?(FarmerFaq) ? "faq" : (source ? "video" : nil),
          source_id: source&.id, source_title: source&.title)
        room.messages.build(sender_type: "farmer", sender_name: @login.full_name.presence || "Farmer", body: params[:body].to_s.strip)
        room.save!
        render json: { success: true, chatroom: room_payload(room) }, status: :created
      end

      def show
        room = own_rooms.find(params[:id])
        messages = room.messages
        messages = messages.where("id > ?", params[:after_id].to_i) if params[:after_id].present?
        messages = messages.limit(100).to_a
        render json: { success: true, chatroom: room_payload(room), messages: messages.map { |message|
          message.slice(:id, :sender_type, :sender_name, :body, :created_at)
        }, next_after_id: messages.last&.id }
      end

      def reply
        room = own_rooms.find(params[:id])
        room.with_lock do
          if room.status == "Closed"
            return render json: { success: false, message: "This conversation is closed." }, status: :unprocessable_entity
          end
          message = room.messages.create!(sender_type: "farmer", sender_name: @login.full_name.presence || "Farmer", body: params[:body].to_s.strip)
          render json: { success: true, message: message.slice(:id, :sender_type, :sender_name, :body, :created_at) }, status: :created
        end
      end

      private

      def query_source
        if params[:faq_id].present?
          FarmerFaq.active.for_state(@login.state_id).where("published_at <= ?", Time.current).find(params[:faq_id])
        elsif params[:video_id].present?
          FarmerVideo.active.for_state(@login.state_id).where("published_at <= ?", Time.current).find(params[:video_id])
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
