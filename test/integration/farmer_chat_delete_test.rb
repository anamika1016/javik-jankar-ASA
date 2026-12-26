require "test_helper"

# Delete for everyone, like WhatsApp.
class FarmerChatDeleteTest < ActionDispatch::IntegrationTest
  setup do
    @farmer = FarmerAppLogin.create!(full_name: "Farmer One", state_id: "1", state_name: "MP")
    @headers = { "Authorization" => "Bearer #{FarmerApiToken.encode(@farmer)}" }
    @room = FarmerChatroom.create!(farmer_app_login: @farmer, subject: "Gehun")
    post "/api/v1/farmer/chatrooms/#{@room.id}/messages", headers: @headers, params: {
      body: "Galti se bheja", voice_note: Rack::Test::UploadedFile.new(StringIO.new("aud"), "audio/mp4", original_filename: "note.m4a") }
    @farmer_message = @room.messages.last
    @staff_message = @room.messages.create!(sender_type: "staff", sender_name: "Support", body: "Jawab")
  end

  def sign_in(user_type)
    user = User.create!(user_name: "del_#{user_type}", password: "secret", first_name: "S", user_type: user_type, status: "Active")
    post login_path, params: { login: user.user_name, password: "secret" }
  end

  def timeline
    get "/api/v1/farmer/chat", headers: @headers
    JSON.parse(response.body)
  end

  test "a farmer deletes their own message for everyone" do
    delete "/api/v1/farmer/chatrooms/#{@room.id}/messages/#{@farmer_message.id}", headers: @headers
    assert_response :ok

    json = timeline
    deleted = json["messages"].find { |m| m["id"] == @farmer_message.id }
    assert_equal [true, FarmerChatMessage::DELETED_TEXT, []], deleted.values_at("deleted", "body", "attachments")
    assert_includes json["deleted_message_ids"], @farmer_message.id
    assert_equal "", @farmer_message.reload.body
    assert_not @farmer_message.attachments.attached?, "the voice file is removed"

    sign_in("admin")
    get farmer_chatroom_path(@room)
    assert_select ".support-message.is-deleted .chat-deleted-text"
  end

  test "a farmer cannot delete a staff message" do
    delete "/api/v1/farmer/chatrooms/#{@room.id}/messages/#{@staff_message.id}", headers: @headers
    assert_response :forbidden
    assert_not @staff_message.reload.deleted?
  end

  test "staff delete their own message; only a moderator deletes a farmer's" do
    sign_in("user")
    post destroy_message_farmer_chatroom_path(@room, message_id: @farmer_message.id)
    assert_not @farmer_message.reload.deleted?
    post destroy_message_farmer_chatroom_path(@room, message_id: @staff_message.id)
    assert @staff_message.reload.deleted?
    assert_equal FarmerChatMessage::DELETED_TEXT, timeline["messages"].find { |m| m["id"] == @staff_message.id }["body"]

    sign_in("admin")
    post destroy_message_farmer_chatroom_path(@room, message_id: @farmer_message.id)
    assert @farmer_message.reload.deleted?
  end

  test "a deleted message leaves the public section and cannot be made public again" do
    sign_in("admin")
    post publish_message_farmer_chatroom_path(@room, message_id: @farmer_message.id)
    assert_equal 1, FarmerComment.kept.count
    post destroy_message_farmer_chatroom_path(@room, message_id: @farmer_message.id)
    assert_equal 0, FarmerComment.kept.count

    post publish_message_farmer_chatroom_path(@room, message_id: @farmer_message.id)
    assert_match "public nahi ho sakta", flash[:alert]
  end
end
