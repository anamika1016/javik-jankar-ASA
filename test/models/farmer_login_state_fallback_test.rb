require "test_helper"
require_relative "../support/farmer_api_stubs"

class FarmerLoginStateFallbackTest < ActiveSupport::TestCase
  test "login takes top-level state when land details omit state" do
    AsaLocationNames.stub_names(state: { "1" => "Madhya Pradesh" }) do
      login = FarmerAppLogin.record_login!(farmer: {
        "id" => "state-fallback", "full_name" => "Farmer", "state_id" => "1",
        "land_details" => [{ "village_id" => "10143" }]
      }, identifier_type: "mobile")
      assert_equal "1", login.state_id
      assert_equal "Madhya Pradesh", login.state_name
    end
  end

  test "land row state still takes precedence over top-level state" do
    AsaLocationNames.stub_names(state: { "1" => "Madhya Pradesh", "8" => "Odisha" }) do
      login = FarmerAppLogin.record_login!(farmer: {
        "id" => "land-state-precedence", "state_id" => "8",
        "land_details" => [{ "state_id" => "1", "village_id" => "10143" }]
      }, identifier_type: "mobile")
      assert_equal "1", login.state_id
      assert_equal "Madhya Pradesh", login.state_name
    end
  end
end
