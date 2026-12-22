class FarmerChatroomsController < ApplicationController
  def index
    load_inbox
    @states = AsaLocationNames.state_options
  end

  def inbox
    load_inbox
    response.headers["Cache-Control"] = "private, no-store"
    render json: { html: render_to_string(partial: "inbox", formats: [:html]) }
  end

  def load_inbox
    @state_filter = params[:state].to_s.strip
    @page = [params[:page].to_i, 1].max
    @status_filter = params[:status].to_s
    @pending_count = FarmerChatroom.where(status: "Open", last_sender_type: "farmer").count
    rooms = FarmerChatroom.includes(:farmer_app_login).order(updated_at: :desc, id: :desc)
    if @state_filter == "unassigned"
      rooms = rooms.where(state_id: [nil, ""])
    elsif @state_filter.present?
      rooms = rooms.where(state_id: @state_filter)
    end
    rooms = rooms.where(status: "Open", last_sender_type: "farmer") if @status_filter == "pending"
    rooms = rooms.where(status: @status_filter) if %w[Open Closed].include?(@status_filter)
    @rooms = rooms.offset((@page - 1) * 50).limit(51).to_a
    @has_next = @rooms.size > 50
    @rooms = @rooms.first(50)
  end
  private :load_inbox

  def show
    @room = FarmerChatroom.find(params[:id])
    load_messages
  end

  def messages
    @room = FarmerChatroom.find(params[:id])
    load_messages
    render partial: "messages", locals: { room: @room, messages: @messages }
  end

  def load_messages
    messages = @room.messages.with_attached_attachments.reorder(id: :desc)
    messages = messages.where("id < ?", params[:before_id].to_i) if params[:before_id].present?
    @messages = messages.limit(100).to_a.reverse
  end
  private :load_messages

  def reply
    room = FarmerChatroom.find(params[:id])
    room.with_lock do
      if room.status == "Closed"
        return redirect_to farmer_chatroom_path(room), alert: "This conversation is closed. Reopen it to reply."
      end
      room.messages.create!(sender_type: "staff",
        sender_name: current_app_user["name"].presence || current_app_user["username"].presence || "Support",
        body: params[:body].to_s.strip, uploads: params.permit(attachments: [])[:attachments])
    end
    redirect_to farmer_chatroom_path(room), notice: "Reply sent."
  rescue ActiveRecord::RecordInvalid => error
    redirect_to farmer_chatroom_path(room), alert: error.record.errors.full_messages.to_sentence
  end

  def attachment
    room = FarmerChatroom.find(params[:id])
    message = room.messages.find(params[:message_id])
    file = message.attachments.find(params[:attachment_id])
    response.headers["Cache-Control"] = "private, no-store"
    response.headers["X-Content-Type-Options"] = "nosniff"
    send_data file.download, type: file.content_type, filename: file.filename.to_s, disposition: "inline"
  end

  def update
    room = FarmerChatroom.find(params[:id])
    room.with_lock { room.update!(status: params[:status].to_s) }
    redirect_to farmer_chatroom_path(room), notice: "Conversation updated."
  rescue ActiveRecord::RecordInvalid => error
    redirect_to farmer_chatroom_path(room), alert: error.record.errors.full_messages.to_sentence
  end
end
