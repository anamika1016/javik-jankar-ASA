require "test_helper"

# Farmers ask in the chat (private). A moderator makes a message public from
# the web Farmer Chatroom; it then shows in every farmer's public section.
class FarmerCommentsTest < ActionDispatch::IntegrationTest
  setup do
    @farmer = FarmerAppLogin.create!(full_name: "Farmer One", state_id: "1", state_name: "MP")
    @other = FarmerAppLogin.create!(full_name: "Farmer Two", state_id: "1", state_name: "MP")
    @headers = { "Authorization" => "Bearer #{FarmerApiToken.encode(@farmer)}" }
    @other_headers = { "Authorization" => "Bearer #{FarmerApiToken.encode(@other)}" }
    @room = FarmerChatroom.create!(farmer_app_login: @farmer, subject: "Gehun")
    @question = @room.messages.create!(sender_type: "farmer", sender_name: "Farmer One", body: "Gehun mein keeda lag gaya, kya karein?")
    @answer = @room.messages.create!(sender_type: "staff", sender_name: "Noushad", body: "Neem ka spray karein.")
  end

  def feed(headers, **params)
    get "/api/v1/farmer/comments", params: params, headers: headers
    assert_response :ok
    JSON.parse(response.body)
  end

  def sign_in(user_type)
    user = User.create!(user_name: "mod_#{user_type}", password: "secret", first_name: "Noushad", user_type: user_type, status: "Active")
    post login_path, params: { login: user.user_name, password: "secret" }
  end

  test "a chat question is private until a moderator makes it public, with its answer" do
    assert_empty feed(@other_headers)["comments"]

    sign_in("admin")
    post publish_message_farmer_chatroom_path(@room, message_id: @question.id)
    assert_redirected_to farmer_chatroom_path(@room)
    post publish_message_farmer_chatroom_path(@room, message_id: @answer.id)

    posts = feed(@other_headers)["comments"]
    assert_equal ["Gehun mein keeda lag gaya, kya karein?"], posts.map { |post| post["body"] }
    assert_equal [["staff", "ASA Support", "Neem ka spray karein."]], posts.first["replies"].map { |r| r.values_at("author_type", "author_name", "body") }
    assert feed(@headers)["comments"].first["mine"]
  end

  test "an answer cannot go public before its question" do
    sign_in("admin")
    post publish_message_farmer_chatroom_path(@room, message_id: @answer.id)
    assert_match "Pehle farmer ka sawaal", flash[:alert]
    assert_empty feed(@other_headers)["comments"]
  end

  test "making a message private hides it again, and public again brings it back" do
    sign_in("admin")
    post publish_message_farmer_chatroom_path(@room, message_id: @question.id)
    post unpublish_message_farmer_chatroom_path(@room, message_id: @question.id)
    assert_empty feed(@other_headers)["comments"]
    post publish_message_farmer_chatroom_path(@room, message_id: @question.id)
    assert_equal 1, feed(@other_headers)["comments"].size
    assert_equal 1, FarmerComment.count
  end

  test "a photo and voice in the chat message go public with it" do
    post "/api/v1/farmer/chatrooms/#{@room.id}/messages", headers: @headers, params: {
      image_file: Rack::Test::UploadedFile.new(StringIO.new("img"), "image/png", original_filename: "crop.png"),
      voice_note: Rack::Test::UploadedFile.new(StringIO.new("aud"), "audio/mp4", original_filename: "note.m4a") }
    assert_response :created
    message = @room.messages.last
    sign_in("admin")
    post publish_message_farmer_chatroom_path(@room, message_id: message.id)

    post_json = feed(@other_headers)["comments"].first
    assert_equal 1, post_json["photo_urls"].size
    get post_json["photo_urls"].first, headers: @other_headers
    assert_response :ok
    get post_json["voice_url"], headers: @other_headers
    assert_response :ok
  end

  test "a question about a video shows under that video" do
    video = FarmerVideo.create!(title: "Organic farming", video_url: "https://www.youtube.com/watch?v=abcdefgh", status: "Active")
    message = @room.messages.create!(sender_type: "farmer", sender_name: "Farmer One", body: "Video ka sawaal", source_type: "video", source_id: video.id, source_title: video.title)
    sign_in("admin")
    post publish_message_farmer_chatroom_path(@room, message_id: message.id)
    assert_equal ["Video ka sawaal"], feed(@other_headers, video_id: video.id)["comments"].map { |p| p["body"] }
  end

  test "a blocked farmer cannot send chat messages until unblocked" do
    sign_in("admin")
    post block_farmer_chatroom_path(@room)
    post "/api/v1/farmer/chatrooms/#{@room.id}/messages", params: { body: "Hello" }, headers: @headers
    assert_response :forbidden
    assert_equal "blocked", JSON.parse(response.body)["error"]
    get "/api/v1/farmer/chat", headers: @headers
    assert_response :ok
    assert JSON.parse(response.body)["blocked"]

    post unblock_farmer_chatroom_path(@room)
    post "/api/v1/farmer/chatrooms/#{@room.id}/messages", params: { body: "Hello" }, headers: @headers
    assert_response :created
  end

  test "only moderators see the buttons and may publish or block" do
    sign_in("user")
    post publish_message_farmer_chatroom_path(@room, message_id: @question.id)
    post block_farmer_chatroom_path(@room)
    assert_equal 0, FarmerComment.count
    assert_not FarmerCommentBlock.blocked?(@farmer.id)
    get farmer_comments_path
    assert_redirected_to dashboard_path

    sign_in("admin")
    get farmer_chatroom_path(@room)
    assert_select "button", text: "🌐 Make Public"
    assert_select "button", text: "⛔ Block User"
  end

  test "the Public Posts page lists public posts and can hide or delete them" do
    sign_in("admin")
    post publish_message_farmer_chatroom_path(@room, message_id: @question.id)
    get farmer_comments_path
    assert_response :ok
    assert_select ".fc-body", text: "Gehun mein keeda lag gaya, kya karein?"

    patch unpublish_farmer_comment_path(FarmerComment.last)
    assert_empty feed(@other_headers)["comments"]
    post publish_message_farmer_chatroom_path(@room, message_id: @question.id)
    delete farmer_comment_path(FarmerComment.last)
    assert_empty feed(@other_headers)["comments"]
  end

  test "login is required for the public section" do
    get "/api/v1/farmer/comments"
    assert_response :unauthorized
  end

  test "a comment from the app under a video goes into the farmer's chat, then public from there" do
    video = FarmerVideo.create!(title: "Organic farming", video_url: "https://www.youtube.com/watch?v=abcdefgh", status: "Active")
    voice = Rack::Test::UploadedFile.new(StringIO.new("aud"), "audio/mp4", original_filename: "note.m4a")
    post "/api/v1/farmer/comments", params: { body: "Video ka sawaal", video_id: video.id, voice: voice }, headers: @headers
    assert_response :created
    json = JSON.parse(response.body)["comment"]
    assert_equal ["private", true], json.values_at("visibility", "mine")
    assert json["voice_url"].present?

    message = @room.messages.last
    assert_equal ["farmer", "Video ka sawaal", "video", video.id], message.values_at(:sender_type, :body, :source_type, :source_id)
    assert message.attachments.attached?
    assert_empty feed(@other_headers, video_id: video.id)["comments"], "private until a moderator makes it public"

    sign_in("admin")
    post publish_message_farmer_chatroom_path(@room, message_id: message.id)
    posts = feed(@other_headers, video_id: video.id)["comments"]
    assert_equal ["Video ka sawaal"], posts.map { |p| p["body"] }
    assert posts.first["voice_url"].present?
  end

  test "a farmer with no chat yet gets one when commenting, and a blocked farmer cannot comment" do
    newcomer = FarmerAppLogin.create!(full_name: "New Farmer", state_id: "1", state_name: "MP")
    headers = { "Authorization" => "Bearer #{FarmerApiToken.encode(newcomer)}" }
    post "/api/v1/farmer/comments", params: { body: "Pehla sawaal" }, headers: headers
    assert_response :created
    assert_equal ["Pehla sawaal"], FarmerChatroom.find_by(farmer_app_login_id: newcomer.id).messages.map(&:body)

    FarmerCommentBlock.create!(farmer_app_login_id: newcomer.id)
    post "/api/v1/farmer/comments", params: { body: "Again" }, headers: headers
    assert_response :forbidden
  end

  test "an empty comment is refused" do
    post "/api/v1/farmer/comments", params: { body: " " }, headers: @headers
    assert_response :unprocessable_entity
  end
end
