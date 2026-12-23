require "test_helper"

class BankVerificationTest < ActionDispatch::IntegrationTest
  setup do
    @farmer = FarmerAppLogin.create!(full_name: "Farmer One", state_id: "1", state_name: "MP")
    @headers = { "Authorization" => "Bearer #{FarmerApiToken.encode(@farmer)}", "Content-Type" => "application/json" }
    @body = { account_number: "123456789012", ifsc: "sbin0001234", consent: true }
  end

  def with_zoop(status:, body:)
    response = Struct.new(:code, :body) do
      def is_a?(klass) = klass == Net::HTTPSuccess ? code.to_i.between?(200, 299) : super
    end.new(status.to_s, body.to_json)
    calls = []
    original = ZoopBankVerifier.instance_method(:post)
    ZoopBankVerifier.define_method(:post) { |task_id| calls << [@account_number, @ifsc, task_id]; response }
    ENV["ZOOP_APP_ID"] = "test-app"
    ENV["ZOOP_API_KEY"] = "test-key"
    yield calls
  ensure
    ZoopBankVerifier.define_method(:post, original)
    ENV.delete("ZOOP_APP_ID")
    ENV.delete("ZOOP_API_KEY")
  end

  test "a verified account returns the bank's name for it" do
    zoop = { success: true, result: { beneficiary_name: "RAM KUMAR", verification_status: "VERIFIED", bank_ref_no: "065123", transaction_remark: "Transaction Successful" } }
    with_zoop(status: 200, body: zoop) do |calls|
      post "/api/v1/farmer/bank/verify", params: @body.to_json, headers: @headers
      assert_response :ok
      json = JSON.parse(response.body)
      assert json["verified"]
      assert_equal "RAM KUMAR", json["account_holder_name"]
      assert_equal "SBIN0001234", json["ifsc"]
      assert_equal [["123456789012", "SBIN0001234"]], calls.map { |call| call.first(2) }
    end
  end

  test "the same endpoint answers on /api/v1/bank/verify" do
    with_zoop(status: 200, body: { success: true, result: { verification_status: "VERIFIED", beneficiary_name: "A" } }) do
      post "/api/v1/bank/verify", params: @body.to_json, headers: @headers
      assert_response :ok
    end
  end

  test "an account the bank does not confirm is not verified" do
    zoop = { success: false, response_code: "102", metadata: { reason_message: "Invalid account number" } }
    with_zoop(status: 422, body: zoop) do
      post "/api/v1/farmer/bank/verify", params: @body.to_json, headers: @headers
      assert_response :ok
      json = JSON.parse(response.body)
      assert_equal false, json["verified"]
      assert_equal "Invalid account number", json["message"]
    end
  end

  test "Zoop rejecting our keys is a server error, not a bad account" do
    with_zoop(status: 401, body: { success: false, response_message: "Invalid Authentication" }) do
      post "/api/v1/farmer/bank/verify", params: @body.to_json, headers: @headers
      assert_response :bad_gateway
    end
  end

  test "login, consent and valid details are required before Zoop is called" do
    with_zoop(status: 200, body: {}) do |calls|
      post "/api/v1/farmer/bank/verify", params: @body.to_json, headers: { "Content-Type" => "application/json" }
      assert_response :unauthorized
      post "/api/v1/farmer/bank/verify", params: @body.merge(consent: false).to_json, headers: @headers
      assert_equal "consent_required", JSON.parse(response.body)["error"]
      post "/api/v1/farmer/bank/verify", params: @body.merge(account_number: "12AB").to_json, headers: @headers
      assert_equal "invalid_account_number", JSON.parse(response.body)["error"]
      post "/api/v1/farmer/bank/verify", params: @body.merge(ifsc: "IBKL123").to_json, headers: @headers
      assert_equal "invalid_ifsc", JSON.parse(response.body)["error"]
      assert_empty calls
    end
  end

  test "without Zoop keys the server says it is not configured" do
    post "/api/v1/farmer/bank/verify", params: @body.to_json, headers: @headers
    assert_response :service_unavailable
    assert_equal "not_configured", JSON.parse(response.body)["error"]
  end
end
