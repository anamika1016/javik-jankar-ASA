require "test_helper"
require "base64"

class FarmerContinuousChatTest < ActionDispatch::IntegrationTest
  PNG = Base64.decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/l9sAAAAASUVORK5CYII=").freeze

  setup do
    @farmer = FarmerAppLogin.create!(full_name: "Pooja")
    @other = FarmerAppLogin.create!(full_name: "Another farmer")
    @headers = { "Authorization" => "Bearer #{FarmerApiToken.encode(@farmer)}" }
  end

  teardown do
    FarmerChatMessage.joins(:farmer_chatroom).where(farmer_chatrooms: { farmer_app_login_id: @farmer.id }).find_each do |message|
      message.attachments.each { |file| file.blob.service.delete(file.blob.key) }
    end
  end

  test "opening repeatedly and sending text photo and voice continues one farmer chat and staff reply reaches same login" do
    post "/api/v1/farmer/chatrooms", params: { title: "Women" }, headers: @headers, as: :json
    assert_response :created
    room_id = response.parsed_body.dig("chatroom", "id")
    assert_no_difference "FarmerChatroom.count" do
      post "/api/v1/farmer/chatrooms", params: { title: "Women" }, headers: @headers, as: :json
      assert_response :created
      assert_equal room_id, response.parsed_body.dig("chatroom", "id")
    end
    post "/api/v1/farmer/chatrooms/#{room_id}/messages", params: { message: "hello", farmer_support: { message: "hello" } }, headers: @headers, as: :json
    assert_response :created
    post "/api/v1/farmer/chatrooms/#{room_id}/messages", params: { image_file: upload("crop.png", "image/png", PNG) }, headers: @headers
    assert_response :created
    assert response.parsed_body.dig("message", "image_url").present?
    post "/api/v1/farmer/chatrooms/#{room_id}/messages", params: { voice_note: upload("voice.wav", "audio/wav", wav) }, headers: @headers
    assert_response :created
    assert response.parsed_body.dig("message", "audio_url").present?
    room = FarmerChatroom.find(room_id)
    assert_equal 3, room.pending_messages_count
    admin = User.create!(user_name: "continuous_admin", password: "secret", user_type: "admin", status: "Active")
    post login_path, params: { login: admin.user_name, password: "secret" }
    get farmer_chatroom_path(room_id)
    assert_response :ok
    assert_select ".messenger-chat-card", count: 1
    assert_select ".support-badge", text: "3 pending"
    assert_select ".support-message.farmer", count: 3
    assert_select "img.support-photo", count: 1
    assert_select "audio source", count: 1
    post reply_farmer_chatroom_path(room_id), params: { body: "Here is your answer" }, as: :json
    assert_response :ok
    assert_equal room_id, response.parsed_body["chatroom_id"]
    assert_equal 0, room.reload.pending_messages_count
    get "/api/v1/farmer/chatrooms", headers: @headers
    assert_equal 1, response.parsed_body["chatrooms"].size
    assert_equal 1, response.parsed_body["unread_replies_count"]
    get "/api/v1/farmer/chat", headers: @headers
    assert_response :ok
    assert_equal ["farmer", "farmer", "farmer", "staff"], response.parsed_body["messages"].map { |message| message["sender_type"] }
    assert_equal "Here is your answer", response.parsed_body["messages"].last["body"]
    image = response.parsed_body["messages"][1]["attachments"].first
    get URI(image["url"]).request_uri, headers: @headers
    assert_response :ok
    assert_equal PNG, response.body.b
    get "/api/v1/farmer/chatrooms/#{room_id}", headers: { "Authorization" => "Bearer #{FarmerApiToken.encode(@other)}" }
    assert_response :not_found
    assert_equal 0, room.reload.unread_replies_count
  end

  test "FAQ and video topics remain in one shared farmer history" do
    faq = FarmerFaq.create!(title: "FAQ topic", answer: "Answer")
    video = FarmerVideo.create!(title: "Video topic", video_url: "https://youtu.be/abc123")
    post "/api/v1/farmer/faqs/#{faq.id}/questions", params: { question: "FAQ followup" }, headers: @headers, as: :json
    room_id = response.parsed_body.dig("chatroom", "id")
    post "/api/v1/farmer/videos/#{video.id}/questions", params: { question: "Video followup" }, headers: @headers, as: :json
    assert_response :created
    assert_equal room_id, response.parsed_body.dig("chatroom", "id")
    assert_equal 1, FarmerChatroom.where(farmer_app_login: @farmer).count
    get "/api/v1/farmer/chatrooms/#{room_id}/messages", headers: @headers
    assert_response :ok
    assert_equal %w[faq video], response.parsed_body["messages"].map { |message| message["source_type"] }
    assert_equal ["FAQ topic", "Video topic"], response.parsed_body["messages"].map { |message| message["source_title"] }
  end

  test "initial timeline includes newest reply even after more than one hundred old messages" do
    room = FarmerChatroom.create!(farmer_app_login: @farmer, subject: "Long chat")
    101.times { |i| room.messages.create!(sender_type: "farmer", sender_name: "Farmer", body: "Old #{i}") }
    reply = room.messages.create!(sender_type: "staff", sender_name: "Support", body: "Newest answer")
    get "/api/v1/farmer/chatrooms/#{room.id}", headers: @headers
    assert_response :ok
    assert_equal 100, response.parsed_body["messages"].size
    assert_equal reply.id, response.parsed_body["messages"].last["id"]
    first_id = response.parsed_body["next_before_id"]
    get "/api/v1/farmer/chatrooms/#{room.id}", params: { before_id: first_id }, headers: @headers
    assert_equal ["Old 0", "Old 1"], response.parsed_body["messages"].map { |message| message["body"] }
  end

  test "nested message payload and missing media produce explicit responses" do
    post "/api/v1/farmer/chatrooms", params: { message: { title: "Help", text: "Nested question" } }, headers: @headers, as: :json
    assert_response :created
    assert_equal "Nested question", response.parsed_body.dig("message", "body")
    id = response.parsed_body.dig("chatroom", "id")
    assert_no_difference "FarmerChatMessage.count" do
      post "/api/v1/farmer/chatrooms/#{id}/messages", params: { message_type: "voice" }, headers: @headers, as: :json
      assert_response :unprocessable_entity
      assert_match(/actual file/, response.parsed_body["message"])
    end
  end

  test "old duplicate room id still accepts messages replies and private media after merging" do
    room = FarmerChatroom.create!(farmer_app_login: @farmer, subject: "Combined history")
    old_id = room.id + 1_000_000
    FarmerChatroomAlias.create!(original_room_id: old_id, farmer_chatroom: room)
    post "/api/v1/farmer/chatrooms/#{old_id}/messages", params: { image: upload("crop.png", "image/png", PNG) }, headers: @headers
    assert_response :created
    message_id = response.parsed_body.dig("message", "id")
    attachment_id = response.parsed_body.dig("message", "attachments").first["id"]
    get "/api/v1/farmer/chatrooms/#{old_id}/messages/#{message_id}/attachments/#{attachment_id}", headers: @headers
    assert_response :ok
    assert_equal PNG, response.body.b
    admin = User.create!(user_name: "old_room_admin", password: "secret", user_type: "admin", status: "Active")
    post login_path, params: { login: admin.user_name, password: "secret" }
    post reply_farmer_chatroom_path(old_id), params: { body: "Reply through old link" }, as: :json
    assert_response :ok
    assert_equal room.id, response.parsed_body["chatroom_id"]
    get "/api/v1/farmer/chatrooms/#{old_id}", headers: @headers
    assert_response :ok
    assert_equal "Reply through old link", response.parsed_body["messages"].last["body"]
    assert_equal room.id, response.parsed_body.dig("chatroom", "id")
    get "/api/v1/farmer/chatrooms/#{old_id}", headers: { "Authorization" => "Bearer #{FarmerApiToken.encode(@other)}" }
    assert_response :not_found
  end

  test "two pending messages remain server rendered and polling returns only later bubbles" do
    room = FarmerChatroom.create!(farmer_app_login: @farmer, subject: "Visible history")
    first = room.messages.create!(sender_type: "farmer", sender_name: "Farmer", body: "First visible message")
    second = room.messages.create!(sender_type: "farmer", sender_name: "Farmer", body: "Second visible message")
    admin = User.create!(user_name: "visible_messages_admin", password: "secret", user_type: "admin", status: "Active")
    post login_path, params: { login: admin.user_name, password: "secret" }
    get farmer_chatroom_path(room)
    assert_response :ok
    assert_select "#farmer-support-messages .support-message", count: 2
    assert_select "#farmer-support-messages [data-message-id='#{first.id}'] p", text: "First visible message"
    assert_select "#farmer-support-messages [data-message-id='#{second.id}'] p", text: "Second visible message"
    assert_select "turbo-frame#farmer-support-messages", count: 0
    2.times do
      get messages_farmer_chatroom_path(room), params: { after_id: second.id }, as: :json
      assert_response :ok
      assert_equal [], response.parsed_body["messages"]
      assert_equal second.id, response.parsed_body["next_after_id"]
    end
    third = room.messages.create!(sender_type: "farmer", sender_name: "Farmer", body: "Third message")
    get messages_farmer_chatroom_path(room), params: { after_id: second.id }, as: :json
    assert_equal [third.id], response.parsed_body["messages"].map { |message| message["id"] }
    assert_includes response.parsed_body["messages"].first["html"], "Third message"
    post reply_farmer_chatroom_path(room), params: { body: "Immediate reply" }, as: :json
    assert_response :ok
    assert_includes response.parsed_body["message_html"], "Immediate reply"
    get farmer_chatroom_path(room)
    assert_select "#farmer-support-messages .support-message", count: 4
  end

  private

  def upload(name, type, data)
    Rack::Test::UploadedFile.new(StringIO.new(data.b), type, original_filename: name)
  end

  def wav
    pcm = "\x00\x00".b * 100
    "RIFF".b + [36 + pcm.bytesize].pack("V") + "WAVEfmt ".b + [16, 1, 1, 8000, 16000, 2, 16].pack("VvvVVvv") + "data".b + [pcm.bytesize].pack("V") + pcm
  end
end
