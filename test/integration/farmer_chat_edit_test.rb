require "test_helper"

# Editing a chat message, like WhatsApp's "edited".
class FarmerChatEditTest < ActionDispatch::IntegrationTest
  setup do
    @farmer = FarmerAppLogin.create!(full_name: "Farmer One", state_id: "1", state_name: "MP")
    @headers = { "Authorization" => "Bearer #{FarmerApiToken.encode(@farmer)}" }
    @room = FarmerChatroom.create!(farmer_app_login: @farmer, subject: "Gehun")
    @farmer_message = @room.messages.create!(sender_type: "farmer", sender_name: "Farmer One", body: "Gehun mein keda")
    @staff_message = @room.messages.create!(sender_type: "staff", sender_name: "Support", body: "Jawab")
  end

  def timeline
    get "/api/v1/farmer/chat", headers: @headers
    JSON.parse(response.body)
  end

  def edit(message, body)
    patch "/api/v1/farmer/chatrooms/#{@room.id}/messages/#{message.id}", params: { body: body }, headers: @headers
  end

  test "a farmer edits their own message and it shows as edited" do
    edit(@farmer_message, "Gehun mein keeda lag gaya")
    assert_response :ok
    json = JSON.parse(response.body)["message"]
    assert_equal ["Gehun mein keeda lag gaya", true], json.values_at("body", "edited")
    assert json["edited_at"].present?

    data = timeline
    assert_equal [{ "id" => @farmer_message.id, "body" => "Gehun mein keeda lag gaya" }],
      data["edited_messages"].map { |m| m.slice("id", "body") }
    assert_equal false, data["messages"].find { |m| m["id"] == @staff_message.id }["edited"]
    assert_equal "Gehun mein keda", @farmer_message.edits.last.previous_body
  end

  test "a farmer cannot edit a support message, an empty text or a deleted message" do
    edit(@staff_message, "changed")
    assert_response :forbidden
    edit(@farmer_message, "  ")
    assert_response :unprocessable_entity
    @farmer_message.delete_for_everyone!(by_type: "farmer", by_name: "Farmer One")
    edit(@farmer_message, "again")
    assert_response :unprocessable_entity
  end

  test "a blocked farmer cannot edit" do
    FarmerCommentBlock.create!(farmer_app_login_id: @farmer.id)
    edit(@farmer_message, "changed")
    assert_response :forbidden
  end

  test "a moderator edits from the web; the web and the public copy show the new text" do
    admin = User.create!(user_name: "edit_admin", password: "secret", first_name: "Admin", user_type: "admin", status: "Active")
    post login_path, params: { login: admin.user_name, password: "secret" }
    post publish_message_farmer_chatroom_path(@room, message_id: @farmer_message.id)
    patch edit_message_farmer_chatroom_path(@room, message_id: @farmer_message.id), params: { body: "Gehun mein keeda" }
    assert_redirected_to farmer_chatroom_path(@room)

    assert_equal "Gehun mein keeda", FarmerComment.find_by(farmer_chat_message_id: @farmer_message.id).body
    get farmer_chatroom_path(@room)
    assert_select ".chat-edited", minimum: 1
  end

  test "deleting a message also clears its edit history" do
    edit(@farmer_message, "second")
    @farmer_message.delete_for_everyone!(by_type: "farmer", by_name: "Farmer One")
    assert_equal [""], @farmer_message.edits.reload.map(&:previous_body)
  end
end
