class FarmerChatReplyPushJob < ApplicationJob
  queue_as :default

  def perform(notification_id)
    notification = FarmerPushMessage.find_by(id: notification_id)
    return unless notification&.status == "Pending"

    message = notification.notifiable
    unless message.is_a?(FarmerChatMessage) && message.sender_type == "staff"
      return notification.update!(status: "Skipped", error: "The reply is no longer available.")
    end

    room = message.farmer_chatroom
    # A private reply goes only to the conversation owner, never a state feed.
    tokens = FarmerDevice.where(farmer_app_login_id: room.farmer_app_login_id).distinct.pluck(:token)
    notification.update!(device_count: tokens.size)
    if tokens.empty?
      return notification.update!(status: "Skipped", error: "This farmer has no registered notification device. The reply remains available in their chat.")
    end

    result = FcmClient.send_notification(tokens: tokens, title: notification.title, body: notification.body,
      data: { type: "chat_reply", id: room.id, chatroom_id: room.id, message_id: message.id,
              deep_link: "farmer://chatrooms/#{room.id}" })
    FarmerDevice.where(token: result.dead_tokens).delete_all if result.dead_tokens.present?
    notification.update!(sent_count: result.sent, failed_count: result.failed, sent_at: Time.current,
      status: result.sent.positive? ? "Sent" : "Failed", error: result.error&.to_s)
  end
end
