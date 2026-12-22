class FarmerChatroomsController < ApplicationController
  def index
    @state_filter = params[:state].to_s.strip
    @page = [params[:page].to_i, 1].max
    rooms = FarmerChatroom.includes(:farmer_app_login).order(id: :desc)
    rooms = rooms.where(state_id: @state_filter) if @state_filter.present?
    @rooms = rooms.offset((@page - 1) * 50).limit(51).to_a
    @has_next = @rooms.size > 50
    @rooms = @rooms.first(50)
    @states = AsaLocationNames.state_options
  end

  def show
    @room = FarmerChatroom.find(params[:id])
    messages = @room.messages.reorder(id: :desc)
    messages = messages.where("id < ?", params[:before_id].to_i) if params[:before_id].present?
    @messages = messages.limit(100).to_a.reverse
  end

  def reply
    room = FarmerChatroom.find(params[:id])
    room.with_lock do
      if room.status == "Closed"
        return redirect_to farmer_chatroom_path(room), alert: "This conversation is closed. Reopen it to reply."
      end
      room.messages.create!(sender_type: "staff",
        sender_name: current_app_user["name"].presence || current_app_user["username"].presence || "Support",
        body: params[:body].to_s.strip)
    end
    redirect_to farmer_chatroom_path(room), notice: "Reply sent."
  rescue ActiveRecord::RecordInvalid => error
    redirect_to farmer_chatroom_path(room), alert: error.record.errors.full_messages.to_sentence
  end

  def update
    room = FarmerChatroom.find(params[:id])
    room.with_lock { room.update!(status: params[:status].to_s) }
    redirect_to farmer_chatroom_path(room), notice: "Conversation updated."
  rescue ActiveRecord::RecordInvalid => error
    redirect_to farmer_chatroom_path(room), alert: error.record.errors.full_messages.to_sentence
  end
end
