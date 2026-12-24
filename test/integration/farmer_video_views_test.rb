require "test_helper"

class FarmerVideoViewsTest < ActionDispatch::IntegrationTest
  setup do
    @farmer = FarmerAppLogin.create!(full_name: "Farmer One", state_id: "1", state_name: "MP", mobile_no: "9876543210", village_name: "Baneya")
    @headers = { "Authorization" => "Bearer #{FarmerApiToken.encode(@farmer)}" }
    @video = FarmerVideo.create!(title: "Organic farming", video_url: "https://www.youtube.com/watch?v=abcdefgh", status: "Active")
  end

  def report(session, watched:, position:, duration: 600, completed: nil)
    post "/api/v1/farmer/videos/#{@video.id}/views",
      params: { session_id: session, watched_seconds: watched, position_seconds: position, duration_seconds: duration, completed: completed }.compact,
      headers: @headers
  end

  test "progress reports for one viewing update a single row" do
    report("s1", watched: 0, position: 0)
    assert_response :ok
    travel 1.minute do
      report("s1", watched: 60, position: 60)
    end
    travel 3.minutes do
      report("s1", watched: 180, position: 560)
    end
    view = FarmerVideoView.sole
    assert_equal [180, 560, 600, true], view.values_at(:watched_seconds, :max_position_seconds, :duration_seconds, :completed)
    assert_equal 93, view.percent_watched
  end

  test "a report sent only on close counts the whole time watched" do
    report("s2", watched: 540, position: 540)
    assert_equal 540, FarmerVideoView.sole.watched_seconds
  end

  test "time watched cannot grow faster than real time or go down" do
    report("s3", watched: 30, position: 30)
    report("s3", watched: 5000, position: 40)
    assert_operator FarmerVideoView.sole.watched_seconds, :<=, 30 + FarmerVideoView::SLACK_SECONDS + 1
    report("s3", watched: 10, position: 10)
    assert_operator FarmerVideoView.sole.watched_seconds, :>=, 30
  end

  test "each opening is a separate viewing" do
    report("a", watched: 60, position: 60)
    report("b", watched: 30, position: 30)
    assert_equal 2, FarmerVideoView.count
  end

  test "login, a session id and a visible video are required" do
    post "/api/v1/farmer/videos/#{@video.id}/views", params: { session_id: "x" }
    assert_response :unauthorized
    post "/api/v1/farmer/videos/#{@video.id}/views", params: {}, headers: @headers
    assert_response :unprocessable_entity
    post "/api/v1/farmer/videos/999999/views", params: { session_id: "x" }, headers: @headers
    assert_response :not_found
  end

  test "the web report shows who watched, how often and how long, for admins only" do
    report("a", watched: 120, position: 120)
    report("b", watched: 60, position: 60)

    user = User.create!(user_name: "views_user", password: "secret", first_name: "Plain", user_type: "user", status: "Active")
    post login_path, params: { login: user.user_name, password: "secret" }
    get farmer_video_views_path
    assert_redirected_to dashboard_path

    admin = User.create!(user_name: "views_admin", password: "secret", first_name: "Admin", user_type: "admin", status: "Active")
    post login_path, params: { login: admin.user_name, password: "secret" }
    get farmer_video_views_path
    assert_response :ok
    assert_select ".vv-strong", text: "Organic farming"
    get farmer_video_views_path(tab: "farmers")
    assert_select ".vv-strong", text: "Farmer One"
    assert_select "td", text: "2"
    assert_select "td", text: "3.0"
    assert_select ".vv-state", text: "All States"
    @video.update!(state_id: "1", state_name: "Madhya Pradesh")
    get farmer_video_views_path(tab: "videos")
    assert_select ".vv-state", text: "Madhya Pradesh"
    get farmer_video_views_path(tab: "views", video_id: @video.id)
    assert_response :ok
    %w[videos farmers views].each do |tab|
      get export_farmer_video_views_path(tab: tab)
      assert_response :ok
    end
  end
end
