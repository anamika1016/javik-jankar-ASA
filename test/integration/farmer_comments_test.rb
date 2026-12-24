require "test_helper"

class FarmerCommentsTest < ActionDispatch::IntegrationTest
  setup do
    @farmer = FarmerAppLogin.create!(full_name: "Farmer One", state_id: "1", state_name: "MP")
    @other = FarmerAppLogin.create!(full_name: "Farmer Two", state_id: "1", state_name: "MP")
    @headers = { "Authorization" => "Bearer #{FarmerApiToken.encode(@farmer)}" }
    @other_headers = { "Authorization" => "Bearer #{FarmerApiToken.encode(@other)}" }
  end

  def comments(headers, **params)
    get "/api/v1/farmer/comments", params: params, headers: headers
    assert_response :ok
    JSON.parse(response.body)
  end

  def sign_in(user_type)
    user = User.create!(user_name: "comments_#{user_type}", password: "secret", first_name: "Noushad", user_type: user_type, status: "Active")
    post login_path, params: { login: user.user_name, password: "secret" }
  end

  test "a farmer's comment stays private until a moderator makes it public" do
    post "/api/v1/farmer/comments", params: { body: "Gehun mein keeda lag gaya, kya karein?" }, headers: @headers
    assert_response :created
    id = JSON.parse(response.body).dig("comment", "id")

    mine = comments(@headers)["comments"]
    assert_equal [[id, "private", true]], mine.map { |c| c.values_at("id", "visibility", "mine") }
    assert_empty comments(@other_headers)["comments"], "another farmer must not see a private comment"

    sign_in("admin")
    patch publish_farmer_comment_path(id)
    assert_redirected_to farmer_comments_path
    assert_equal [id], comments(@other_headers)["comments"].map { |c| c["id"] }
  end

  test "a moderator reply follows its comment: private to the farmer, then public with it" do
    comment = FarmerComment.create!(farmer_app_login: @farmer, thread_farmer_app_login_id: @farmer.id,
      author_type: "farmer", author_name: "Farmer One", body: "Question")
    sign_in("admin")
    post reply_farmer_comment_path(comment), params: { body: "Neem ka spray karein." }

    assert_equal ["Neem ka spray karein."], comments(@headers)["comments"].first["replies"].map { |r| r["body"] }
    assert_empty comments(@other_headers)["comments"]

    patch publish_farmer_comment_path(comment)
    assert_equal ["Neem ka spray karein."], comments(@other_headers)["comments"].first["replies"].map { |r| r["body"] }
  end

  test "a farmer's reply to a public comment is private until made public" do
    root = FarmerComment.create!(farmer_app_login: @other, thread_farmer_app_login_id: @other.id, author_type: "farmer",
      author_name: "Farmer Two", body: "Public question", visibility: "public")
    post "/api/v1/farmer/comments", params: { body: "Mujhe bhi yahi dikkat", parent_id: root.id }, headers: @headers
    assert_response :created
    assert_empty comments(@other_headers)["comments"].first["replies"]
    assert_equal 1, comments(@headers)["comments"].first["replies"].size
  end

  test "a voice note can be posted and played back only by those who can see it" do
    voice = Rack::Test::UploadedFile.new(StringIO.new("fake-audio"), "audio/mp4", original_filename: "note.m4a")
    post "/api/v1/farmer/comments", params: { voice: voice }, headers: @headers
    assert_response :created
    json = JSON.parse(response.body)["comment"]
    assert json["voice_url"].present?

    get "/api/v1/farmer/comments/#{json['id']}/voice", headers: @headers
    assert_response :ok
    get "/api/v1/farmer/comments/#{json['id']}/voice", headers: @other_headers
    assert_response :not_found
  end

  test "an empty comment or a non-audio file is refused" do
    post "/api/v1/farmer/comments", params: { body: " " }, headers: @headers
    assert_response :unprocessable_entity
    image = Rack::Test::UploadedFile.new(StringIO.new("img"), "image/png", original_filename: "a.png")
    post "/api/v1/farmer/comments", params: { voice: image }, headers: @headers
    assert_response :unprocessable_entity
  end

  test "a blocked farmer can read but not post, until unblocked" do
    sign_in("admin")
    post block_farmer_comments_path, params: { farmer_app_login_id: @farmer.id }
    assert FarmerCommentBlock.blocked?(@farmer.id)

    assert comments(@headers)["blocked"]
    post "/api/v1/farmer/comments", params: { body: "Hello" }, headers: @headers
    assert_response :forbidden

    post unblock_farmer_comments_path, params: { farmer_app_login_id: @farmer.id }
    post "/api/v1/farmer/comments", params: { body: "Hello" }, headers: @headers
    assert_response :created
  end

  test "comments under a video are separate from the general wall" do
    video = FarmerVideo.create!(title: "Organic farming", video_url: "https://www.youtube.com/watch?v=abcdefgh", status: "Active")
    post "/api/v1/farmer/comments", params: { body: "Video ka sawaal", video_id: video.id }, headers: @headers
    assert_response :created
    assert_equal 1, comments(@headers, video_id: video.id)["comments"].size
    assert_empty comments(@headers)["comments"]
  end

  test "a deleted comment disappears and login is required" do
    comment = FarmerComment.create!(farmer_app_login: @farmer, thread_farmer_app_login_id: @farmer.id, author_type: "farmer", author_name: "F", body: "x")
    sign_in("admin")
    delete farmer_comment_path(comment)
    assert_empty comments(@headers)["comments"]

    get "/api/v1/farmer/comments"
    assert_response :unauthorized
  end

  test "only a moderator opens the moderation page" do
    sign_in("user")
    get farmer_comments_path
    assert_redirected_to dashboard_path

    FarmerComment.create!(farmer_app_login: @farmer, thread_farmer_app_login_id: @farmer.id, author_type: "farmer", author_name: "Farmer One", body: "Pending question")
    sign_in("admin")
    get farmer_comments_path
    assert_response :ok
    assert_select ".fc-body", text: "Pending question"
  end
end
