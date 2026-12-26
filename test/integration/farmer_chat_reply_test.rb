require "test_helper"

# Reply to one particular message, like WhatsApp.
class FarmerChatReplyTest < ActionDispatch::IntegrationTest
  setup do
    @farmer = FarmerAppLogin.create!(full_name: "Farmer One", state_id: "1", state_name: "MP")
    @headers = { "Authorization" => "Bearer #{FarmerApiToken.encode(@farmer)}" }
    @room = FarmerChatroom.create!(farmer_app_login: @farmer, subject: "Gehun")
    @question = @room.messages.create!(sender_type: "farmer", sender_name: "Farmer One", body: "Keeda lag gaya, kya karein?")
    @answer = @room.messages.create!(sender_type: "staff", sender_name: "Support", body: "Neem ka spray karein.")
  end

  def timeline
    get "/api/v1/farmer/chat", headers: @headers
    JSON.parse(response.body)["messages"]
  end

  test "a farmer replies to a particular support message" do
    post "/api/v1/farmer/chatrooms/#{@room.id}/messages", params: { body: "Kitna daalna hai?", reply_to_id: @answer.id }, headers: @headers
    assert_response :created
    reply = timeline.last
    assert_equal({ "id" => @answer.id, "sender_type" => "staff", "sender_name" => "Support", "kind" => "text",
                   "preview" => "Neem ka spray karein.", "deleted" => false }, reply["reply_to"])
    assert_nil timeline.first["reply_to"]
  end

  test "staff reply to a particular farmer message from the web, and the quote shows" do
    user = User.create!(user_name: "reply_admin", password: "secret", first_name: "Support", user_type: "admin", status: "Active")
    post login_path, params: { login: user.user_name, password: "secret" }
    post reply_farmer_chatroom_path(@room), params: { body: "5 ml per litre", reply_to_id: @question.id }
    assert_equal @question.id, @room.messages.last.reply_to.id

    get farmer_chatroom_path(@room)
    assert_select ".chat-quote span", text: "Keeda lag gaya, kya karein?"
    assert_select "button.chat-reply-btn", minimum: 3
    assert_equal "Keeda lag gaya, kya karein?", timeline.last.dig("reply_to", "preview")
  end

  test "a reply to a message in another chat is refused" do
    other = FarmerChatroom.create!(farmer_app_login: FarmerAppLogin.create!(full_name: "Other"), subject: "X")
    foreign = other.messages.create!(sender_type: "farmer", sender_name: "Other", body: "private")
    post "/api/v1/farmer/chatrooms/#{@room.id}/messages", params: { body: "hi", reply_to_id: foreign.id }, headers: @headers
    assert_response :unprocessable_entity
  end

  test "a quote of a deleted message says it was deleted" do
    post "/api/v1/farmer/chatrooms/#{@room.id}/messages", params: { body: "Kitna?", reply_to_id: @answer.id }, headers: @headers
    @answer.delete_for_everyone!(by_type: "staff", by_name: "Support")
    assert_equal [true, FarmerChatMessage::DELETED_TEXT], timeline.last["reply_to"].values_at("deleted", "preview")
  end
end
