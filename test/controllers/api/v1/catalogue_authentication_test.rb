require "test_helper"

class Api::V1::CatalogueAuthenticationTest < ActionDispatch::IntegrationTest
  CATALOGUE_PATHS = %w[
    /api/v1/crop-masters /api/v1/units /api/v1/seed-masters
    /api/v1/crop-seasons /api/v1/crop-types /api/v1/crops
    /api/v1/seed-crops /api/v1/seed-varieties /api/v1/seed-products
  ].freeze

  setup do
    @login = FarmerAppLogin.create!(full_name: "Catalogue test farmer")
  end

  test "farmer session can load shared catalogues" do
    token = FarmerApiToken.encode(@login)
    CATALOGUE_PATHS.each do |path|
      get path, headers: { "Authorization" => "Bearer #{token}" }
      assert_response :success
      assert_equal true, response.parsed_body["success"], path
    end
  end

  test "shared catalogues reject missing invalid expired and deleted farmer sessions" do
    deleted_token = FarmerApiToken.encode(@login)
    expired_token = FarmerApiToken.encode(@login, expires_in: -1.minute)
    @login.destroy!

    [nil, "invalid-token", expired_token, deleted_token].each do |token|
      CATALOGUE_PATHS.each do |path|
        headers = token ? { "Authorization" => "Bearer #{token}" } : {}
        get path, headers: headers
        assert_response :unauthorized
      end
    end
  end

  test "farmer session still cannot access staff APIs" do
    get "/api/v1/accepted-agreements",
      headers: { "Authorization" => "Bearer #{FarmerApiToken.encode(@login)}" }
    assert_response :unauthorized
  end
end
