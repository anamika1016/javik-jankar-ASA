require "test_helper"
require_relative "../support/farmer_location_api_stubs"

class FarmerProcurementRequestsTest < ActionDispatch::IntegrationTest
  include FarmerLocationApiStubs
  setup do
    zone = location_zone(state_id: "9", state: "Uttar Pradesh", district: "Lucknow", block: "Test Block",
      grams: [["g1", "Test GP"]], villages: [["v1", "Test Village"]])
    stub_entry_location_apis(offices: [location_office("f1", "FCO One", "FCO", zones: [zone])],
      villages: { "b1" => [{ "id" => "v1", "name" => "Test Village", "gram_panchayat_id" => "g1" }] })
    @login = FarmerAppLogin.create!(full_name: "Procurement Farmer", mobile_no: "7898071513",
      state_id: "9", state_name: "Uttar Pradesh", district_name: "Lucknow", block_name: "Test Block",
      gram_panchayat_name: "Test GP", village_name: "Test Village")
    @headers = { "Authorization" => "Bearer #{FarmerApiToken.encode(@login)}" }
    @fields = { quantity: "10", unit: "Quintal", delivery_location: "Test village", additional_note: "Call before delivery" }
  end

  teardown { restore_entry_location_apis }

  def create_catalogue
    create = ->(slug, data) { ModuleEntry.create!(module_slug: slug, data: data.merge("status" => "Active")) }
    @season = create.call("crop-season-master", "crop_season_name" => "Kharif")
    @type = create.call("crop-type-master", "crop_season" => "Kharif", "crop_type_name" => "Cereal")
    @crop = create.call("crop-master", "crop_season" => "Kharif", "crop_type" => "Cereal", "crop_name" => "Paddy", "grade" => "A")
    @seed = create.call("seed-crop-master", "seed_crop_name" => "Soybean")
    @variety = create.call("seed-variety-master", "seed_crop" => "Soybean", "seed_variety_name" => "JS 9560")
    @product = create.call("seed-product-master", "seed_crop" => "Soybean", "seed_variety" => "JS 9560", "seed_brand_name" => "Test brand", "supplier_company_name" => "Supplier", "amount" => "1000", "amount_status" => "Inactive")
    @unit = create.call("unit-master", "unit_name" => "Quintal")
  end

  test "both form options provide live cascading master dropdowns and units" do
    create_catalogue
    path = "/api/v1/farmer/sell-crop-requests/form-options"
    get path, headers: @headers
    assert_response :success
    assert_includes response.parsed_body.dig("catalogue", "crop_seasons").map { |row| row["id"] }, @season.id
    assert_empty response.parsed_body.dig("catalogue", "crop_types")
    assert_includes response.parsed_body["units"], { "id" => @unit.id, "name" => "Quintal" }
    get path, params: { crop_season_id: @season.id }, headers: @headers
    assert_equal [@type.id], response.parsed_body.dig("catalogue", "crop_types").map { |row| row["id"] }
    get path, params: { crop_season_id: @season.id, crop_type_id: @type.id }, headers: @headers
    assert_equal [@crop.id], response.parsed_body.dig("catalogue", "crops").map { |row| row["id"] }
    path = "/api/v1/farmer/seed-purchase-requests/form-options"
    get path, headers: @headers
    assert_equal [@seed.id], response.parsed_body.dig("catalogue", "seed_crops").map { |row| row["id"] }
    assert_empty response.parsed_body.dig("catalogue", "seed_varieties")
    get path, params: { seed_crop_id: @seed.id }, headers: @headers
    assert_equal [@variety.id], response.parsed_body.dig("catalogue", "seed_varieties").map { |row| row["id"] }
    get path, params: { seed_crop_id: @seed.id, seed_variety_id: @variety.id }, headers: @headers
    assert_equal [@product.id], response.parsed_body.dig("catalogue", "seed_products").map { |row| row["id"] }
    @product.update!(data: @product.data.merge("status" => "Inactive"))
    get path, params: { seed_crop_id: @seed.id, seed_variety_id: @variety.id }, headers: @headers
    assert_empty response.parsed_body.dig("catalogue", "seed_products")
  end

  test "selected catalogue hierarchy and farmer inputs persist in API and web records" do
    create_catalogue
    [ ["sell-crop-requests", { crop_season_id: @season.id, crop_type_id: @type.id, crop_id: @crop.id }, "crop_season", "Kharif"],
      ["seed-purchase-requests", { seed_crop_id: @seed.id, seed_variety_id: @variety.id, seed_product_id: @product.id }, "seed_variety", "JS 9560"] ].each do |path, selection, field, expected|
      post "/api/v1/farmer/#{path}", params: @fields.merge(selection), headers: @headers, as: :json
      assert_response :created
      saved = response.parsed_body["request"]
      assert_equal expected, saved.dig("catalogue_details", field)
      selection.each { |key, value| assert_equal value, saved.dig("catalogue_details", key.to_s) }
      assert_equal "Uttar Pradesh", saved["state_name"]
      assert_equal "Test Village", saved["village_name"]
      get "/api/v1/farmer/#{path}", headers: @headers
      assert_equal saved, response.parsed_body["requests"].first
      get "/api/v1/farmer/#{path}/#{saved['id']}", headers: @headers
      assert_equal saved, response.parsed_body["request"]
    end
    assert_nil FarmerProcurementRequest.where(request_kind: "seed_purchase").last.catalogue_details["amount"]
    @crop.update!(data: @crop.data.merge("crop_name" => "Renamed later"))
    assert_equal "Paddy", FarmerProcurementRequest.where(request_kind: "crop_sale").last.catalogue_details["name"]
    admin = User.create!(user_name: "catalogue_admin", password: "secret", first_name: "Admin", user_type: "admin", status: "Active")
    post login_path, params: { login: admin.user_name, password: "secret" }
    get sell_crop_requests_path
    assert_response :success
    assert_select "dd", text: "Kharif"
    assert_select "dd", text: "Cereal"
    get seed_purchase_requests_path
    assert_response :success
    assert_select "dd", text: "Soybean"
    assert_select "dd", text: "JS 9560"
  end

  test "incomplete mismatched and inactive catalogue selections cannot submit" do
    create_catalogue
    other_season = ModuleEntry.create!(module_slug: "crop-season-master", data: { "crop_season_name" => "Rabi", "status" => "Active" })
    other_type = ModuleEntry.create!(module_slug: "crop-type-master", data: { "crop_season" => "Rabi", "crop_type_name" => "Cereal", "status" => "Active" })
    assert_no_difference "FarmerProcurementRequest.count" do
      [{ crop_season_id: other_season.id, crop_id: @crop.id }, { crop_type_id: other_type.id, crop_id: @crop.id },
       { crop_season_id: @season.id }, { seed_product_id: @product.id }].each do |selection|
        post "/api/v1/farmer/sell-crop-requests", params: @fields.merge(selection), headers: @headers, as: :json
        assert_response :unprocessable_entity
      end
      other_seed = ModuleEntry.create!(module_slug: "seed-crop-master", data: { "seed_crop_name" => "Moong", "status" => "Active" })
      other_variety = ModuleEntry.create!(module_slug: "seed-variety-master", data: { "seed_crop" => "Moong", "seed_variety_name" => "JS 9560", "status" => "Active" })
      [{ seed_crop_id: other_seed.id, seed_product_id: @product.id }, { seed_variety_id: other_variety.id, seed_product_id: @product.id }].each do |selection|
        post "/api/v1/farmer/seed-purchase-requests", params: @fields.merge(selection), headers: @headers, as: :json
        assert_response :unprocessable_entity
      end
      @crop.update!(data: @crop.data.merge("status" => "Inactive"))
      post "/api/v1/farmer/sell-crop-requests", params: @fields.merge(crop_id: @crop.id), headers: @headers, as: :json
      assert_response :unprocessable_entity
    end
  end

  test "both forms default to the logged-in farmer location" do
    %w[seed-purchase-requests sell-crop-requests].each do |path|
      get "/api/v1/farmer/#{path}/form-options", headers: @headers
      assert_response :success
      body = response.parsed_body
      assert body["state_locked"]
      assert_equal "9", body.dig("defaults", "state_id")
      assert_equal "Lucknow", body.dig("selected", "district_name")
      assert_equal [["Uttar Pradesh", "9"]], body.dig("options", "state_id")
      assert_includes body.dig("options", "village_name"), ["Test Village", "Test Village"]
    end
  end

  test "locations are saved as a snapshot and changing a parent clears inherited children" do
    %w[seed-purchase-requests sell-crop-requests].each do |path|
      post "/api/v1/farmer/#{path}", params: @fields, headers: @headers, as: :json
      assert_response :created
      saved = FarmerProcurementRequest.find(response.parsed_body.dig("request", "id"))
      assert_equal @login.attributes.slice(*FarmerProcurementRequest::LOCATION_FIELDS, "state_name"),
        saved.attributes.slice(*FarmerProcurementRequest::LOCATION_FIELDS, "state_name")
      @login.update!(village_name: "Changed later")
      assert_equal "Test Village", saved.reload.village_name
      @login.update!(village_name: "Test Village")
      post "/api/v1/farmer/#{path}", params: @fields.merge(district_name: "New District", block_name: "New Block"), headers: @headers, as: :json
      assert_response :created
      details = response.parsed_body["request"]
      assert_equal "New District", details["district_name"]
      assert_equal "New Block", details["block_name"]
      assert_nil details["gram_panchayat_name"]
      assert_nil details["village_name"]
    end
  end

  test "cannot submit or request options for a different state" do
    %w[seed-purchase-requests sell-crop-requests].each do |path|
      assert_no_difference "FarmerProcurementRequest.count" do
        post "/api/v1/farmer/#{path}", params: @fields.merge(state_id: "1"), headers: @headers, as: :json
        assert_response :unprocessable_entity
      end
      get "/api/v1/farmer/#{path}/form-options", params: { state_id: "1" }, headers: @headers
      assert_response :unprocessable_entity
    end
  end

  test "farmer submits both forms and sees only own requests" do
    %w[seed-purchase-requests sell-crop-requests].each do |path|
      assert_difference "FarmerProcurementRequest.count", 1 do
        post "/api/v1/farmer/#{path}", params: @fields, headers: @headers, as: :json
        assert_response :created
      end
      id = response.parsed_body.dig("request", "id")
      row = FarmerProcurementRequest.find(id)
      assert_equal @login, row.farmer_app_login
      assert_equal "Submitted", row.status
      get "/api/v1/farmer/#{path}/#{id}", headers: @headers
      assert_response :success
      other = FarmerAppLogin.create!(full_name: "Other farmer")
      get "/api/v1/farmer/#{path}/#{id}", headers: { "Authorization" => "Bearer #{FarmerApiToken.encode(other)}" }
      assert_response :not_found
      get "/api/v1/farmer/#{path}", headers: @headers
      assert_equal [id], response.parsed_body["requests"].map { |item| item["id"] }
    end
  end

  test "missing token and invalid forms do not save" do
    assert_no_difference "FarmerProcurementRequest.count" do
      post "/api/v1/farmer/seed-purchase-requests", params: @fields, as: :json
      assert_response :unauthorized
      post "/api/v1/farmer/sell-crop-requests", params: @fields.merge(quantity: 0), headers: @headers, as: :json
      assert_response :unprocessable_entity
      post "/api/v1/farmer/seed-purchase-requests", params: @fields.merge(seed_product_id: 0), headers: @headers, as: :json
      assert_response :unprocessable_entity
      post "/api/v1/farmer/sell-crop-requests", params: @fields.merge(crop_images: ["fake-blob-id"]), headers: @headers, as: :json
      assert_response :unprocessable_entity
    end
  end

  test "crop sale accepts an uploaded photo and returns it with the details" do
    file = Tempfile.new(["crop", ".png"])
    file.binmode
    file.write(Base64.decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII="))
    file.rewind
    upload = Rack::Test::UploadedFile.new(file.path, "image/png")
    post "/api/v1/farmer/sell-crop-requests", params: @fields.merge(quality_grade: "A", expected_price: "2500", crop_images: [upload]), headers: @headers
    assert_response :created
    data = response.parsed_body["request"]
    assert_equal "A", data["quality_grade"]
    assert_equal "2500.0", data["expected_price"]
    assert_equal 1, data["crop_images"].size
    assert data["crop_images"].first["url"].present?
  ensure
    file&.close!
  end

  test "staff token cannot create a farmer request" do
    staff = User.create!(user_name: "procurement_staff", password: "secret", first_name: "Staff", user_type: "admin", status: "Active")
    assert_no_difference "FarmerProcurementRequest.count" do
      post "/api/v1/farmer/seed-purchase-requests", params: @fields, headers: { "Authorization" => "Bearer #{ApiAuthToken.encode(staff)}" }, as: :json
      assert_response :unauthorized
      assert_equal "wrong_token_type", response.parsed_body["error"]
    end
  end

  test "farmer can edit and delete only their own seed and crop requests" do
    %w[seed-purchase-requests sell-crop-requests].each do |path|
      post "/api/v1/farmer/#{path}", params: @fields, headers: @headers, as: :json
      assert_response :created
      id = response.parsed_body.dig("request", "id")
      original_catalogue = response.parsed_body.dig("request", "catalogue_details")

      patch "/api/v1/farmer/#{path}/#{id}", params: @fields.merge(quantity: "12", additional_note: "Updated by farmer", district_name: "Updated district"), headers: @headers, as: :json
      assert_response :success
      updated = response.parsed_body["request"]
      assert_equal "12.0", updated["quantity"]
      assert_equal "Updated by farmer", updated["additional_note"]
      assert_equal "Updated district", updated["district_name"]
      assert_nil updated["block_name"]
      assert_equal original_catalogue, updated["catalogue_details"]

      other = FarmerAppLogin.create!(full_name: "Other farmer")
      other_headers = { "Authorization" => "Bearer #{FarmerApiToken.encode(other)}" }
      patch "/api/v1/farmer/#{path}/#{id}", params: { quantity: "99" }, headers: other_headers, as: :json
      assert_response :not_found
      delete "/api/v1/farmer/#{path}/#{id}", headers: other_headers
      assert_response :not_found
      delete "/api/v1/farmer/#{path}/#{id}", headers: @headers
      assert_response :success
      assert_not FarmerProcurementRequest.exists?(id)
    end
  end

  test "web shows submitted details in the corresponding menus" do
    post "/api/v1/farmer/seed-purchase-requests", params: @fields, headers: @headers, as: :json
    assert_response :created
    admin = User.create!(user_name: "procurement_admin", password: "secret", first_name: "Admin", user_type: "admin", status: "Active")
    post login_path, params: { login: admin.user_name, password: "secret" }
    get seed_purchase_requests_path
    assert_response :success
    assert_select "dd", text: "Procurement Farmer"
    assert_select "dd", text: "Call before delivery"
    assert_select "dd", text: "Uttar Pradesh"
    assert_select "dd", text: "Lucknow"
    assert_select "dd", text: "Test Block"
    assert_select "dd", text: "Test GP"
    assert_select "dd", text: "Test Village"
    assert_select ".procurement-stats .procurement-stat", count: 4
    assert_select "details summary", text: "View details"
    assert_select ".procurement-row-actions a", text: "Edit"
    assert_select ".procurement-row-actions button", text: "Delete"
    assert_select "select[name='state_id']", count: 0
    assert_select "select[name='district_name']", count: 0
    assert_select "select[name='block_name']", count: 0
    assert_select "select[name='gram_panchayat_name']", count: 0
    assert_select "select[name='village_name']", count: 0
    assert_select "input[name='q']"
    get seed_purchase_requests_path(q: "Nobody matches")
    assert_response :success
    assert_select ".procurement-empty h3", text: "No matching requests"
    get seed_purchase_requests_path(q: "Procurement Farmer")
    assert_response :success
    assert_select "dd", text: "Procurement Farmer"
    get seed_purchase_requests_path(state_id: "1")
    assert_response :success
    assert_select "dd", text: "Procurement Farmer"
    get sell_crop_requests_path
    assert_response :success
    assert_select "dd", text: "Procurement Farmer", count: 0
    assert_select ".procurement-empty h3", text: "No requests yet"
  end

  test "web edit and delete actions update and remove the saved request" do
    post "/api/v1/farmer/sell-crop-requests", params: @fields, headers: @headers, as: :json
    id = response.parsed_body.dig("request", "id")
    admin = User.create!(user_name: "procurement_edit_admin", password: "secret", first_name: "Admin", user_type: "admin", status: "Active")
    post login_path, params: { login: admin.user_name, password: "secret" }

    get edit_sell_crop_request_path(id)
    assert_response :success
    assert_select "form[action='#{sell_crop_request_path(id)}']"
    assert_select "input[name='farmer_procurement_request[quantity]']"

    patch sell_crop_request_path(id), params: { farmer_procurement_request: {
      quantity: "15", unit: "Kg", delivery_location: "Updated delivery", additional_note: "Web edit",
      district_name: "Edited district", block_name: "Edited block", gram_panchayat_name: "Edited GP", village_name: "Edited village"
    } }
    assert_redirected_to sell_crop_requests_path
    row = FarmerProcurementRequest.find(id)
    assert_equal BigDecimal("15"), row.quantity
    assert_equal "Web edit", row.additional_note
    assert_equal "Edited village", row.village_name

    delete sell_crop_request_path(id)
    assert_redirected_to sell_crop_requests_path
    assert_not FarmerProcurementRequest.exists?(id)
  end
end
