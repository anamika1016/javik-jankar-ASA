require "test_helper"
require_relative "../support/farmer_api_stubs"
require_relative "../support/farmer_location_api_stubs"

class FarmerLocationsAndNewsViewsTest < ActionDispatch::IntegrationTest
  include FarmerApiStubs
  include FarmerLocationApiStubs

  setup do
    zone = location_zone(grams: [["g1", "Gram One"]], villages: [["v1", "Village One"]])
    stub_entry_location_apis(offices: [location_office("f1", "FCO One", "FCO", zones: [zone]),
      location_office("t1", "TO One", "TO", parent_id: "f1", zones: [zone])],
      villages: { "b1" => [{ "id" => "v1", "name" => "Village One", "gram_panchayat_id" => "g1" }] })
    @farmer = FarmerAppLogin.create!(full_name: "Reader", mobile_no: "9876543210", state_id: "1", state_name: "MP",
      district_name: "Dhar", block_name: "Manawar", gram_panchayat_name: "Gram One", village_name: "Village One", fco_name: "FCO One")
    @headers = { "Authorization" => "Bearer #{FarmerApiToken.encode(@farmer)}" }
    @news = FarmerNewsItem.create!(title: "Local news", state_id: "1", district_name: "Dhar", block_name: "Manawar")
  end

  teardown { restore_entry_location_apis }

  def sign_in_admin
    user = User.create!(user_name: "location_admin", password: "secret", first_name: "Admin", user_type: "admin", status: "Active")
    post login_path, params: { login: user.user_name, password: "secret" }
  end

  test "form lookup cascades without exposing farmer identity" do
    sign_in_admin
    get farmer_locations_path, params: { state_id: "1", district_name: "Dhar" }
    assert_response :ok
    assert_includes response.parsed_body.dig("options", "block_name"), ["Manawar", "Manawar"]
    refute_includes response.body, @farmer.mobile_no
  end

  test "location fields are in entry forms only and survive create edit and list" do
    sign_in_admin
    [[farmer_news_index_path, "farmer_news_item"], [farmer_videos_path, "farmer_video"], [farmer_faqs_path, "farmer_faq"]].each do |path, scope|
      get path
      assert_response :ok
      assert_select "select[name='#{scope}[block_name]']"
      assert_select "select[name='#{scope}[gram_panchayat_name]']"
      assert_select "select[name='#{scope}[fco_name]']", count: 0
      assert_select "select[name='#{scope}[to_name]']", count: 0
      assert_select ".farmer-form-grid > .farmer-location-grid.span-12" do
        assert_select "label.farmer-field.span-4", count: 5
      end
      assert_select "select[name='block_name']", count: 0
      assert_select "select[name='state_id']", count: 0
    end
    post farmer_news_index_path, params: { farmer_news_item: { title: "Saved entry", state_id: "1", district_name: "Dhar", block_name: "Manawar", gram_panchayat_name: "Gram One", village_name: "Village One", fco_name: "FCO One", to_name: "TO One" } }
    assert_response :redirect
    news = FarmerNewsItem.find_by!(title: "Saved entry")
    assert_equal "Gram One", news.gram_panchayat_name
    assert_nil news.fco_name
    assert_nil news.to_name
    get edit_farmer_news_path(news)
    assert_response :ok
    assert_select "select[name='farmer_news_item[block_name]'] option[selected]", text: "Manawar"
    get farmer_news_index_path
    assert_select "small.farmer-sub", text: /Dhar \/ Manawar \/ Gram One \/ Village One/
  end

  test "read-only pages have no new location filters" do
    sign_in_admin
    [farmer_app_logins_path(date: "all"), bank_verifications_path, farmer_chatrooms_path, farmer_comments_path, farmer_news_views_path].each do |path|
      get path
      assert_response :ok
      assert_select "[data-controller='farmer-locations']", count: 0
      assert_select "select[name='block_name']", count: 0
    end
  end

  test "FCO remains available to callers outside the scoped Farmer 360 displays" do
    helper = Object.new.extend(FarmerLocationsHelper)
    assert_includes helper.farmer_location_text(@farmer), "FCO One"
    refute_includes helper.farmer_location_text(@farmer, include_office: false), "FCO One"
  end

  test "saved locations control feed visibility at every selected level" do
    @news.update!(district_name: "Another District", block_name: "Another Block", fco_name: "Another FCO")
    get "/api/v1/farmer/news", headers: @headers
    assert_response :ok
    assert_not_includes response.parsed_body.fetch("news").map { |row| row["id"] }, @news.id
    post "/api/v1/farmer/news/#{@news.id}/views", params: { session_id: "open-local" }, headers: @headers
    assert_response :not_found
  end

  test "matching location is shown, blank location means all, and mismatch is hidden" do
    @farmer.update!(district_name: "Dhar", block_name: "Manawar", gram_panchayat_name: "Gram One", village_name: "Village One")
    matching = FarmerNewsItem.create!(title: "Matching village", state_id: "1", state_name: "MP",
      district_name: "Dhar", block_name: "Manawar", gram_panchayat_name: "Gram One", village_name: "Village One")
    wrong_village = FarmerNewsItem.create!(title: "Other village", state_id: "1", state_name: "MP",
      district_name: "Dhar", block_name: "Manawar", gram_panchayat_name: "Gram One", village_name: "Village Two")
    all_states = FarmerNewsItem.create!(title: "All farmers")

    get "/api/v1/farmer/news", headers: @headers
    assert_response :ok
    ids = response.parsed_body.fetch("news").map { |row| row["id"] }
    assert_includes ids, matching.id
    assert_includes ids, all_states.id
    assert_not_includes ids, wrong_village.id

    matching_video = FarmerVideo.create!(title: "Matching video", video_url: "https://youtu.be/abc123",
      state_id: "1", state_name: "MP", district_name: "Dhar", block_name: "Manawar",
      gram_panchayat_name: "Gram One", village_name: "Village One")
    wrong_video = FarmerVideo.create!(title: "Other video", video_url: "https://youtu.be/def456",
      state_id: "1", state_name: "MP", district_name: "Dhar", block_name: "Manawar",
      gram_panchayat_name: "Gram One", village_name: "Village Two")
    get "/api/v1/farmer/videos", headers: @headers
    assert_response :ok
    video_ids = response.parsed_body.fetch("videos").map { |row| row["id"] }
    assert_includes video_ids, matching_video.id
    assert_not_includes video_ids, wrong_video.id
  end

  test "news reporting is idempotent and rejects session reuse for other news" do
    2.times do
      post "/api/v1/farmer/news/#{@news.id}/views", params: { session_id: "open-one" }, headers: @headers
      assert_response :ok
    end
    assert_equal 1, FarmerNewsView.count
    another = FarmerNewsItem.create!(title: "Another")
    post "/api/v1/farmer/news/#{another.id}/views", params: { session_id: "open-one" }, headers: @headers
    assert_response :conflict
    assert_equal 1, FarmerNewsView.count
  end

  test "view reporting rejects unauthenticated hidden future and invalid requests" do
    post "/api/v1/farmer/news/#{@news.id}/views", params: { session_id: "x" }
    assert_response :unauthorized
    post "/api/v1/farmer/news/#{@news.id}/views", headers: @headers
    assert_response :unprocessable_entity
    [{ state_id: "2" }, { status: "Inactive" }, { published_at: 1.day.from_now }].each do |attributes|
      news = FarmerNewsItem.create!(attributes.merge(title: "Hidden"))
      post "/api/v1/farmer/news/#{news.id}/views", params: { session_id: "hidden" }, headers: @headers
      assert_response :not_found
    end
    assert_equal 0, FarmerNewsView.count
  end

  test "news reports retain all tabs and exports" do
    FarmerNewsView.create!(farmer_app_login: @farmer, farmer_news_item: @news, session_id: "one", viewed_at: Time.current)
    sign_in_admin
    %w[news farmers views].each do |tab|
      get farmer_news_views_path(tab: tab)
      assert_response :ok
      assert_select "h1", "News Views"
      assert_select "[data-controller='farmer-locations']", count: 0
      get export_farmer_news_views_path(tab: tab)
      assert_response :ok
    end
  end
end
