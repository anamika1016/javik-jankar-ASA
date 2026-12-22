require "test_helper"
require "base64"

class FarmerChatAttachmentsTest < ActionDispatch::IntegrationTest
  PNG = Base64.decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/l9sAAAAASUVORK5CYII=").freeze

  setup do
    @farmer = FarmerAppLogin.create!(full_name: "Photo Farmer")
    @other = FarmerAppLogin.create!(full_name: "Other Farmer")
    @headers = { "Authorization" => "Bearer #{FarmerApiToken.encode(@farmer)}" }
    @room = FarmerChatroom.create!(farmer_app_login: @farmer, subject: "Crop help")
  end

  teardown do
    FarmerChatMessage.where(farmer_chatroom_id: FarmerChatroom.where(farmer_app_login_id: [@farmer.id, @other.id]).select(:id)).find_each do |message|
      message.attachments.each { |file| file.blob.service.delete(file.blob.key) }
    end
  end

  test "farmer sends image without text and staff sees it" do
    post "/api/v1/farmer/chatrooms/#{@room.id}/messages", params: { image: upload("crop.png", "image/png", PNG) }, headers: @headers
    assert_response :created
    attachment = response.parsed_body.dig("message", "attachments").first
    assert_equal "image", attachment["kind"]
    assert_equal "image/png", attachment["content_type"]
    assert_equal PNG.bytesize, attachment["byte_size"]
    get URI(attachment["url"]).request_uri, headers: @headers
    assert_response :ok
    assert_equal PNG, response.body.b
    assert_equal "nosniff", response.headers["X-Content-Type-Options"]
    assert_equal "Photo message", @room.reload.last_message_preview
    staff_login
    get farmer_chatroom_path(@room)
    assert_response :ok
    assert_select "img.support-photo", count: 1
    file = @room.messages.last.attachments.first
    get attachment_farmer_chatroom_path(@room, message_id: @room.messages.last.id, attachment_id: file.id)
    assert_response :ok
    assert_equal PNG, response.body.b
  end

  test "voice-only upload is playable and downloadable with farmer authentication" do
    post "/api/v1/farmer/chatrooms/#{@room.id}/messages", params: { voice: upload("voice.wav", "audio/wav", wav) }, headers: @headers
    assert_response :created
    attachment = response.parsed_body.dig("message", "attachments").first
    assert_equal "audio", attachment["kind"]
    assert_equal "Voice message", @room.reload.last_message_preview
    get URI(attachment["url"]).request_uri, headers: @headers
    assert_response :ok
    assert_equal wav, response.body.b
    staff_login
    get farmer_chatroom_path(@room)
    assert_select "audio[controls] source", count: 1
  end

  test "text image and voice together work on initial FAQ question" do
    faq = FarmerFaq.create!(title: "Crop FAQ", answer: "Answer")
    post "/api/v1/farmer/faqs/#{faq.id}/questions", params: {
      question: "Please check my crop", attachments: [upload("crop.png", "image/png", PNG), upload("voice.wav", "audio/wav", wav)]
    }, headers: @headers
    assert_response :created
    id = response.parsed_body.dig("chatroom", "id")
    get "/api/v1/farmer/chatrooms/#{id}", headers: @headers
    assert_response :ok
    message = response.parsed_body["messages"].first
    assert_equal "Please check my crop", message["body"]
    assert_equal %w[audio image], message["attachments"].map { |file| file["kind"] }.sort
  end

  test "staff can reply with image and audio without text" do
    staff_login
    post reply_farmer_chatroom_path(@room), params: { attachments: [upload("advice.png", "image/png", PNG), upload("answer.wav", "audio/wav", wav)] }
    assert_redirected_to farmer_chatroom_path(@room)
    get "/api/v1/farmer/chatrooms/#{@room.id}", headers: @headers
    assert_response :ok
    message = response.parsed_body["messages"].last
    assert_equal "staff", message["sender_type"]
    assert_equal 2, message["attachments"].size
    assert_equal false, response.parsed_body.dig("chatroom", "reply_pending")
  end

  test "private attachments reject another farmer missing auth and wrong message" do
    post "/api/v1/farmer/chatrooms/#{@room.id}/messages", params: { image: upload("crop.png", "image/png", PNG) }, headers: @headers
    assert_response :created
    message_id = response.parsed_body.dig("message", "id")
    file = @room.messages.last.attachments.first
    path = api_v1_farmer_chat_attachment_path(id: @room.id, message_id: message_id, attachment_id: file.id)
    get path
    assert_response :unauthorized
    get path, headers: { "Authorization" => "Bearer #{FarmerApiToken.encode(@other)}" }
    assert_response :not_found
    another = @room.messages.create!(sender_type: "farmer", sender_name: "Farmer", body: "Other message")
    get api_v1_farmer_chat_attachment_path(id: @room.id, message_id: another.id, attachment_id: file.id), headers: @headers
    assert_response :not_found
    get attachment_farmer_chatroom_path(@room, message_id: message_id, attachment_id: file.id)
    assert_redirected_to login_path
  end

  test "unsupported empty oversized and excessive uploads do not create messages" do
    [
      { image: upload("bad.svg", "image/svg+xml", '<svg xmlns="http://www.w3.org/2000/svg"></svg>') },
      { audio: upload("empty.wav", "audio/wav", "") },
      { image: upload("large.png", "image/png", PNG + "x" * 10.megabytes) },
      { attachments: 6.times.map { upload("crop.png", "image/png", PNG) } },
      { image: "some-signed-blob-id" }
    ].each do |payload|
      assert_no_difference ["FarmerChatMessage.count", "ActiveStorage::Blob.count"] do
        post "/api/v1/farmer/chatrooms/#{@room.id}/messages", params: payload, headers: @headers
        assert_response :unprocessable_entity
      end
    end
  end

  test "closed thread does not accept media" do
    @room.update!(status: "Closed")
    assert_no_difference "FarmerChatMessage.count" do
      post "/api/v1/farmer/chatrooms/#{@room.id}/messages", params: { image: upload("crop.png", "image/png", PNG) }, headers: @headers
      assert_response :unprocessable_entity
    end
  end

  private

  def upload(name, type, data)
    Rack::Test::UploadedFile.new(StringIO.new(data.b), type, original_filename: name)
  end

  def wav
    pcm = "\x00\x00".b * 100
    "RIFF".b + [36 + pcm.bytesize].pack("V") + "WAVEfmt ".b + [16, 1, 1, 8000, 16000, 2, 16].pack("VvvVVvv") + "data".b + [pcm.bytesize].pack("V") + pcm
  end

  def staff_login
    admin = User.create!(user_name: "attachment_admin", password: "secret", first_name: "Support", user_type: "admin", status: "Active")
    post login_path, params: { login: admin.user_name, password: "secret" }
  end
end
