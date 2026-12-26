require "test_helper"

class FarmerRegisterAuthenticationTest < ActionDispatch::IntegrationTest
  test "ASA authentication failure is a service failure and never starts OTP issuance" do
    original = AsaApiClient.method(:get)
    AsaApiClient.define_singleton_method(:get) do |*args, **kwargs|
      raise AsaApiClient::AuthenticationError, "expired upstream token"
    end
    Rails.cache.clear

    assert_no_difference "FarmerLoginOtpRequest.count" do
      post "/api/v1/farmer/login/otp/send",
        params: { mobile_no: "7898071513" }.to_json,
        headers: { "Content-Type" => "application/json" }
    end

    assert_response :service_unavailable
    assert_equal false, response.parsed_body["success"]
    assert_equal "Farmer register authentication is unavailable. Please contact support.",
      response.parsed_body["message"]
  ensure
    AsaApiClient.define_singleton_method(:get, original) if original
    Rails.cache.clear
  end
end
