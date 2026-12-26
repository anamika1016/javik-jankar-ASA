require "test_helper"
require_relative "../support/farmer_location_api_stubs"

class FarmerLocationsTest < ActiveSupport::TestCase
  include FarmerLocationApiStubs

  setup do
    @zone = location_zone(grams: [["g1", "Gram One"], ["g2", "Gram Two"]])
    @offices = [location_office("f1", "Producer Company", "FCO", zones: [@zone]),
      location_office("t1", "Field Office One", "TO", parent_id: "f1", zones: [@zone]),
      location_office("f2", "Other Company", "FCO", zones: [location_zone(state_id: "8", state: "Odisha", district: "Balangir", block_id: "b2", block: "Turekela")]),
      location_office("t2", "Other TO", "TO", parent_id: "f2")]
    stub_entry_location_apis(offices: @offices, villages: { "b1" => [
      { "id" => "v1", "name" => "Village One", "gram_panchayat_id" => "g1" },
      { "id" => "v2", "name" => "Village Two", "gram_panchayat_id" => "g2" }
    ] })
  end

  teardown { restore_entry_location_apis }

  test "all location choices use Target Mapping API territories" do
    ModuleEntry.create!(module_slug: "district-master", data: { "state" => "Madhya Pradesh", "district_name" => "Local District", "status" => "Active" })
    FarmerAppLogin.create!(state_id: "1", state_name: "Madhya Pradesh", district_name: "Login District")
    options = FarmerLocations.options(state_id: "1", district_name: "Dhar", block_name: "Manawar")
    assert_equal [["Madhya Pradesh", "1"], ["Odisha", "8"]], options["state_id"]
    assert_equal [["Dhar", "Dhar"]], options["district_name"]
    assert_equal [["Manawar", "Manawar"]], options["block_name"]
    assert_equal [["Gram One", "Gram One"], ["Gram Two", "Gram Two"]], options["gram_panchayat_name"]
    assert_equal [["Village One", "Village One"], ["Village Two", "Village Two"]], options["village_name"]
    assert_equal [["Producer Company", "Producer Company"]], options["fco_name"]
  end

  test "villages use gram panchayat ids from the same block API" do
    options = FarmerLocations.options(state_id: "1", district_name: "Dhar", block_name: "Manawar", gram_panchayat_name: "Gram Two")
    assert_equal [["Village Two", "Village Two"]], options["village_name"]
  end

  test "TO comes from category and parent id rather than office name text" do
    assert_empty FarmerLocations.options({})["to_name"]
    assert_equal [["Field Office One", "Field Office One"]], FarmerLocations.options(fco_name: "Producer Company")["to_name"]
    assert_equal [["Other TO", "Other TO"]], FarmerLocations.options(fco_name: "Other Company")["to_name"]
  end

  test "API outage does not mix in local offices or farmer records" do
    OfficeTerritoryDirectory.define_singleton_method(:items) { [] }
    ModuleEntry.create!(module_slug: "office-mapping-add", data: { "office_name" => "FCO-C Local", "sub_office_name" => "TO Local", "status" => "Active" })
    assert FarmerLocations.options({}).values.all?(&:empty?)
  end
end
