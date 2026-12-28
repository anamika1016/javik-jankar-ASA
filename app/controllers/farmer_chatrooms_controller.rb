class FarmerChatroomsController < ApplicationController
  # Who may make chat messages public and block farmers: an admin, or a user
  # given the "Public Posts" menu in Access Control.
  MODERATOR_KEY = "public-posts".freeze

  helper_method :chat_moderator?, :public_message?, :farmer_blocked?
  before_action :require_moderator, only: %i[publish_message unpublish_message block unblock]
  def index
    load_inbox
    @states = AsaLocationNames.state_options
    @room = @rooms.first
    @selected_room_id = @room&.id
    load_messages if @room
  end

  def inbox
    load_inbox
    response.headers["Cache-Control"] = "private, no-store"
    render json: { html: render_to_string(partial: "inbox", formats: [:html]), pending_count: @pending_count }
  end

  def load_inbox
    @state_filter = params[:state].to_s.strip
    @page = [params[:page].to_i, 1].max
    @status_filter = params[:status].to_s
    @selected_room_id = params[:selected_id].to_i
    @pending_count = FarmerChatroom.where(status: "Open").sum(:pending_messages_count)
    rooms = FarmerChatroom.includes(:farmer_app_login).order(updated_at: :desc, id: :desc)
    if @state_filter == "unassigned"
      rooms = rooms.where(state_id: [nil, ""])
    elsif @state_filter.present?
      rooms = rooms.where(state_id: @state_filter)
    end
    rooms = rooms.where(status: "Open").where("pending_messages_count > 0") if @status_filter == "pending"
    rooms = rooms.where(status: @status_filter) if %w[Open Closed].include?(@status_filter)
    @rooms = rooms.offset((@page - 1) * 50).limit(51).to_a
    @has_next = @rooms.size > 50
    @rooms = @rooms.first(50)
  end
  private :load_inbox

  def show
    load_inbox
    @states = AsaLocationNames.state_options
    @room = FarmerChatroom.resolve(params[:id])
    @selected_room_id = @room.id
    load_messages
  end

  def messages
    @room = FarmerChatroom.resolve(params[:id])
    load_messages
    response.headers["Cache-Control"] = "private, no-store"
    if request.format.json?
      render json: { chatroom_id: @room.id,
        messages: @messages.map { |message| { id: message.id,
          html: render_to_string(partial: "message", formats: [:html], locals: { room: @room, message: message }) } },
        next_after_id: @messages.last&.id || params[:after_id].to_i }
    else
      render partial: "messages", locals: { room: @room, messages: @messages }
    end
  end

  def load_messages
    messages = @room.messages.with_attached_attachments.includes(:deletion, :edits, reply_to: [:deletion, { attachments_attachments: :blob }])
    if params[:after_id].present?
      @messages = messages.where("id > ?", params[:after_id].to_i).limit(100).to_a
    else
      messages = messages.where("id < ?", params[:before_id].to_i) if params[:before_id].present?
      @messages = messages.reorder(id: :desc).limit(100).to_a.reverse
    end
  end
  private :load_messages

  def reply
    room = FarmerChatroom.resolve(params[:id])
    room.with_lock do
      if room.status == "Closed"
        if request.format.json?
          return render json: { success: false, message: "This conversation is closed. Reopen it to reply." }, status: :unprocessable_entity
        end
        return redirect_to farmer_chatroom_path(room), alert: "This conversation is closed. Reopen it to reply."
      end
      reply_to_id = params[:reply_to_id].presence || room.messages.where(sender_type: "farmer").order(id: :desc).pick(:id)
      @reply = room.messages.create!(sender_type: "staff",
        sender_name: current_app_user["name"].presence || current_app_user["username"].presence || "Support",
        body: params[:body].to_s.strip, uploads: params.permit(attachments: [])[:attachments],
        reply_to_id: reply_to_id)
      publish_reply_for_farmer_app!(@reply)
    end
    if request.format.json?
      render json: { success: true, message_id: @reply.id, chatroom_id: room.id,
        message_html: render_to_string(partial: "message", formats: [:html], locals: { room: room, message: @reply }) }
    else
      redirect_to farmer_chatroom_path(room), notice: "Reply saved in the farmer's app conversation."
    end
  rescue ActiveRecord::RecordInvalid => error
    if request.format.json?
      render json: { success: false, message: error.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
    else
      redirect_to farmer_chatroom_path(room), alert: error.record.errors.full_messages.to_sentence
    end
  end

  def attachment
    room = FarmerChatroom.resolve(params[:id])
    message = room.messages.find(params[:message_id])
    file = message.attachments.find(params[:attachment_id])
    response.headers["Cache-Control"] = "private, no-store"
    response.headers["X-Content-Type-Options"] = "nosniff"
    send_data file.download, type: file.content_type, filename: file.filename.to_s, disposition: "inline"
  end

  def publish_message
    room = FarmerChatroom.resolve(params[:id])
    message = room.messages.find(params[:message_id])
    FarmerComment.publish_chat_message!(message, by: moderator_name)
    redirect_to farmer_chatroom_path(room), notice: "Message public kar diya gaya. Ab app ke public section mein sab farmers ko dikhega."
  rescue ArgumentError, ActiveRecord::RecordInvalid => error
    redirect_to farmer_chatroom_path(room), alert: error.message
  end

  def unpublish_message
    room = FarmerChatroom.resolve(params[:id])
    message = room.messages.find(params[:message_id])
    FarmerComment.where(farmer_chat_message_id: message.id).find_each(&:unpublish!)
    redirect_to farmer_chatroom_path(room), notice: "Message private kar diya gaya."
  end

  # Delete for everyone. Staff can delete staff messages; a moderator can also
  # delete a farmer's message.
  def destroy_message
    room = FarmerChatroom.resolve(params[:id])
    message = room.messages.find(params[:message_id])
    unless message.sender_type == "staff" || chat_moderator?
      return redirect_to farmer_chatroom_path(room), alert: "Farmer ka message sirf moderator delete kar sakta hai."
    end

    message.delete_for_everyone!(by_type: "staff", by_name: moderator_name)
    redirect_to farmer_chatroom_path(room), notice: "Message sabke liye delete kar diya gaya."
  end

  def edit_message
    room = FarmerChatroom.resolve(params[:id])
    message = room.messages.find(params[:message_id])
    unless chat_moderator?
      return redirect_to farmer_chatroom_path(room), alert: "Message edit karne ka right aapke paas nahi hai."
    end
    message.edit_body!(params[:body], by_type: "staff", by_name: moderator_name)
    redirect_to farmer_chatroom_path(room), notice: "Message edit kar diya gaya."
  rescue ActiveRecord::RecordInvalid
    redirect_to farmer_chatroom_path(room), alert: "Deleted message ya empty message edit nahi kar sakte."
  end

  def block
    room = FarmerChatroom.resolve(params[:id])
    FarmerCommentBlock.find_or_create_by!(farmer_app_login_id: room.farmer_app_login_id) { |block| block.blocked_by = moderator_name }
    redirect_to farmer_chatroom_path(room), notice: "Farmer block kar diya gaya. Ab wo message nahi bhej payega."
  end

  def unblock
    room = FarmerChatroom.resolve(params[:id])
    FarmerCommentBlock.where(farmer_app_login_id: room.farmer_app_login_id).delete_all
    redirect_to farmer_chatroom_path(room), notice: "Farmer unblock kar diya gaya."
  end

  def update
    room = FarmerChatroom.resolve(params[:id])
    room.with_lock { room.update!(status: params[:status].to_s) }
    redirect_to farmer_chatroom_path(room), notice: "Conversation updated."
  rescue ActiveRecord::RecordInvalid => error
    redirect_to farmer_chatroom_path(room), alert: error.record.errors.full_messages.to_sentence
  end

  private

  def chat_moderator?
    return @chat_moderator if defined?(@chat_moderator)

    keys = helpers.allowed_sidebar_keys
    @chat_moderator = keys.nil? || keys.include?(MODERATOR_KEY)
  end

  def require_moderator
    redirect_to farmer_chatrooms_path, alert: "Message public karne ya block karne ka right aapke paas nahi hai." unless chat_moderator?
  end

  def public_message?(message)
    @public_message_ids ||= {}
    room_id = message.farmer_chatroom_id
    @public_message_ids[room_id] ||= FarmerComment.kept.where(visibility: "public",
      farmer_chat_message_id: FarmerChatMessage.where(farmer_chatroom_id: room_id).select(:id)).pluck(:farmer_chat_message_id).to_set
    @public_message_ids[room_id].include?(message.id)
  end

  def farmer_blocked?(room)
    @blocked_logins ||= {}
    @blocked_logins.fetch(room.farmer_app_login_id) { @blocked_logins[room.farmer_app_login_id] = FarmerCommentBlock.blocked?(room.farmer_app_login_id) }
  end

  def moderator_name
    [current_app_user&.dig("name"), current_app_user&.dig("username")].map { |value| value.to_s.strip }.find(&:present?) || "Moderator"
  end

  # The farmer app polls the public comments endpoint for video questions.
  # When staff replies to a farmer question from this screen, publish the
  # question/reply pair immediately so text and voice reach that same feed.
  def publish_reply_for_farmer_app!(reply)
    parent_message = reply.reply_to
    return unless parent_message&.sender_type == "farmer"

    parent_post = FarmerComment.find_by(farmer_chat_message_id: parent_message.id)
    parent_post ||= FarmerComment.publish_chat_message!(parent_message, by: moderator_name)
    reply_post = FarmerComment.publish_chat_message!(reply, by: moderator_name) unless FarmerComment.exists?(farmer_chat_message_id: reply.id, visibility: "public")
    # Keep the reply under the exact farmer question selected in the video
    # thread, rather than guessing the latest question in the room.
    reply_post ||= FarmerComment.find_by(farmer_chat_message_id: reply.id)
    reply_post&.update!(parent: parent_post, context_type: parent_post.context_type,
      context_id: parent_post.context_id, context_title: parent_post.context_title,
      thread_farmer_app_login_id: parent_post.thread_farmer_app_login_id)
  rescue ArgumentError, ActiveRecord::RecordInvalid => error
    Rails.logger.warn("Farmer app reply sync skipped: #{error.message}")
  end
end
