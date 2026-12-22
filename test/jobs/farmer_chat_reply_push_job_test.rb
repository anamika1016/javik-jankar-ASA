require "test_helper"

class FarmerChatReplyPushJobTest < ActiveJob::TestCase
  setup do
    @farmer = FarmerAppLogin.create!(full_name: "Conversation owner", state_id: "1")
    @other = FarmerAppLogin.create!(full_name: "Other farmer in same state", state_id: "1")
    @room = FarmerChatroom.create!(farmer_app_login: @farmer, state_id: "1", subject: "Help")
    @sent = []
    sent = @sent
    holder = self
    @original_sender = FcmClient.method(:send_notification)
    FcmClient.define_singleton_method(:send_notification) do |**arguments|
      sent << arguments
      holder.instance_variable_get(:@result) || FcmClient::Result.new(sent: arguments[:tokens].size, failed: 0, dead_tokens: [])
    end
  end

  teardown do
    FcmClient.define_singleton_method(:send_notification, @original_sender)
  end

  test "staff reply queues notification only to the owning farmer even in the same state" do
    FarmerDevice.register!(login: @farmer, token: "owner-phone")
    FarmerDevice.register!(login: @other, token: "other-phone")
    reply = nil
    assert_enqueued_with(job: FarmerChatReplyPushJob) do
      reply = @room.messages.create!(sender_type: "staff", sender_name: "Support", body: "Your private answer")
    end
    notification = reply.push_messages.sole
    FarmerChatReplyPushJob.perform_now(notification.id)
    assert_equal ["owner-phone"], @sent.sole[:tokens]
    assert_equal "chat_reply", @sent.sole[:data][:type]
    assert_equal @room.id, @sent.sole[:data][:chatroom_id]
    assert_equal reply.id, @sent.sole[:data][:message_id]
    assert_equal "farmer://chatrooms/#{@room.id}", @sent.sole[:data][:deep_link]
    assert_equal "Sent", notification.reload.status
    assert_equal 1, notification.sent_count
    FarmerChatReplyPushJob.perform_now(notification.id)
    assert_equal 1, @sent.size
  end

  test "no registered device skips push but the reply remains available" do
    reply = @room.messages.create!(sender_type: "staff", sender_name: "Support", body: "Answer")
    notification = reply.push_messages.sole
    FarmerChatReplyPushJob.perform_now(notification.id)
    assert_equal "Skipped", notification.reload.status
    assert_equal "Answer", @room.messages.find(reply.id).body
    assert_empty @sent
  end

  test "Firebase configuration failure never removes a saved reply" do
    FarmerDevice.register!(login: @farmer, token: "owner-phone")
    @result = FcmClient::Result.new(sent: 0, failed: 1, dead_tokens: [], error: :not_configured)
    reply = @room.messages.create!(sender_type: "staff", sender_name: "Support", body: "Answer")
    notification = reply.push_messages.sole
    FarmerChatReplyPushJob.perform_now(notification.id)
    assert_equal "Failed", notification.reload.status
    assert_equal "not_configured", notification.error
    assert FarmerChatMessage.exists?(reply.id)
  end

  test "farmer messages do not queue staff reply notifications" do
    assert_no_enqueued_jobs only: FarmerChatReplyPushJob do
      message = @room.messages.create!(sender_type: "farmer", sender_name: "Farmer", body: "Question")
      assert_empty message.push_messages
    end
  end
end
