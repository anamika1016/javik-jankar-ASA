require "test_helper"

class BankVerificationTest < ActionDispatch::IntegrationTest
  setup do
    @farmer = FarmerAppLogin.create!(full_name: "Farmer One", state_id: "1", state_name: "MP", farmer_external_id: "ASA-777", mobile_no: "9876543210")
    @headers = { "Authorization" => "Bearer #{FarmerApiToken.encode(@farmer)}", "Content-Type" => "application/json" }
    @body = { account_number: "123456789012", ifsc: "sbin0001234", consent: true }
    # Tests never reach the real ASA register.
    @original_lookup = FarmerRegisterLookup.method(:by_mobile)
    FarmerRegisterLookup.define_singleton_method(:by_mobile) { |*_args, **_opts| FarmerRegisterLookup::Result.new(error: "not found") }
  end

  teardown do
    FarmerRegisterLookup.define_singleton_method(:by_mobile, @original_lookup)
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

  def with_register(farmer)
    original = FarmerRegisterLookup.method(:by_mobile)
    FarmerRegisterLookup.define_singleton_method(:by_mobile) { |*_args, **_opts| FarmerRegisterLookup::Result.new(farmer: farmer) }
    yield
  ensure
    FarmerRegisterLookup.define_singleton_method(:by_mobile, original)
  end

  test "each check Zoop answers is saved with the farmer's ASA 360 id" do
    zoop = { success: true, result: { beneficiary_name: "RAM KUMAR", verification_status: "VERIFIED", bank_ref_no: "065123" } }
    with_register({ "id" => "ASA-777", "farmer_unique_id" => "MPU-0042", "family_details" => { "registration_number" => "FAMILY-ID" } }) do
      with_zoop(status: 200, body: zoop) do
        post "/api/v1/farmer/bank/verify", params: @body.merge(bank_name: "State Bank of India", relation: "Self").to_json, headers: @headers
      end
    end
    json = JSON.parse(response.body)
    saved = BankVerification.find(json["verification_id"])
    assert_equal "MPU-0042", json["asa360_id"]
    assert_equal ["MPU-0042", "Farmer One", "9876543210", "State Bank of India", "123456789012", "SBIN0001234", "RAM KUMAR", "Self", true, "Farmer"],
      saved.values_at(:asa360_id, :farmer_name, :mobile_no, :bank_name, :account_number, :ifsc, :account_holder_name, :relation, :verified, :verified_by_type)
  end

  test "the register's internal id is never saved as the ASA 360 id" do
    with_register({ "id" => "OTHER-1", "farmer_unique_id" => "MPU-9999" }) do
      with_zoop(status: 200, body: { success: true, result: { verification_status: "VERIFIED" } }) do
        post "/api/v1/farmer/bank/verify", params: @body.to_json, headers: @headers
      end
    end
    assert_nil BankVerification.last.asa360_id, "a register row for another farmer must not be used"
    assert_equal "State Bank of India", BankVerification.last.bank_name, "bank name comes from the IFSC when the app sends none"
  end

  test "the family's registration number is never saved as the farmer's ASA 360 id" do
    with_register({ "id" => "ASA-777", "family_details" => { "registration_number" => "FAMILY-ID" } }) do
      with_zoop(status: 200, body: { success: true, result: { verification_status: "VERIFIED" } }) do
        post "/api/v1/farmer/bank/verify", params: @body.to_json, headers: @headers
      end
    end
    assert_nil BankVerification.last.asa360_id
  end

  test "an ASA 360 id sent by the app is saved instead of the login's" do
    with_zoop(status: 422, body: { success: false, metadata: { reason_message: "Invalid account number" } }) do
      post "/api/v1/farmer/bank/verify", params: @body.merge(asa360_id: "ASA-900").to_json, headers: @headers
    end
    saved = BankVerification.last
    assert_equal "ASA-900", saved.asa360_id
    assert_equal false, saved.verified
    assert_equal "Invalid account number", saved.message
  end

  test "checks that never reach Zoop are not saved" do
    post "/api/v1/farmer/bank/verify", params: @body.merge(consent: false).to_json, headers: @headers
    post "/api/v1/farmer/bank/verify", params: @body.to_json, headers: @headers
    assert_equal 0, BankVerification.count
  end

  test "only an admin opens the Bank Verifications page" do
    BankVerification.create!(asa360_id: "ASA-777", farmer_name: "Farmer One", account_number: "123456789012", ifsc: "SBIN0001234", verified: true)
    user = User.create!(user_name: "bank_user", password: "secret", first_name: "Plain", user_type: "user", status: "Active")
    post login_path, params: { login: user.user_name, password: "secret" }
    get bank_verifications_path
    assert_redirected_to dashboard_path
    get export_bank_verifications_path
    assert_redirected_to dashboard_path

    admin = User.create!(user_name: "bank_admin", password: "secret", first_name: "Admin", user_type: "admin", status: "Active")
    post login_path, params: { login: admin.user_name, password: "secret" }
    get bank_verifications_path
    assert_response :ok
    assert_select "td", text: "ASA-777"
    get bank_verifications_path(q: "ASA-777", status: "verified")
    assert_response :ok
    get export_bank_verifications_path
    assert_response :ok
  end

  test "the app can read the farmer's saved bank verification report again" do
    zoop = { success: true, result: { beneficiary_name: "RAM KUMAR", verification_status: "VERIFIED", bank_ref_no: "065123" } }
    with_zoop(status: 200, body: zoop) do
      post "/api/v1/farmer/bank/verify", params: @body.merge(bank_name: "State Bank of India", relation: "Self", farmer_unique_id: "MPU-1").to_json, headers: @headers
    end
    other = FarmerAppLogin.create!(full_name: "Other", state_id: "1")
    BankVerification.create!(farmer_app_login_id: other.id, account_number: "999999999999", ifsc: "SBIN0000001", verified: true)

    get "/api/v1/farmer/bank/verifications", headers: @headers
    assert_response :ok
    json = JSON.parse(response.body)
    assert_equal 1, json["verifications"].size, "only this farmer's own verifications"
    assert_equal [true, "RAM KUMAR", "State Bank of India", "123456789012", "SBIN0001234", "Self", "MPU-1"],
      json["latest"].values_at("verified", "account_holder_name", "bank_name", "account_number", "ifsc", "relation", "asa360_id")

    get "/api/v1/farmer/bank/verifications"
    assert_response :unauthorized
  end

  test "the report includes checks a Jeevika Jankar ran for this farmer and pages through all of them" do
    BankVerification.create!(mobile_no: "9876543210", farmer_name: "Farmer One", account_number: "111111111111", ifsc: "SBIN0000001",
      verified: true, verified_by_type: "Vrp", verified_by_name: "JJ")
    101.times { |n| BankVerification.create!(farmer_app_login_id: @farmer.id, account_number: "2222222#{n.to_s.rjust(5, '0')}", ifsc: "SBIN0000002", verified: false) }

    get "/api/v1/farmer/bank/verifications", headers: @headers
    json = JSON.parse(response.body)
    assert_equal 102, json["total"]
    assert_equal 100, json["verifications"].size
    assert json["next_before_id"].present?

    get "/api/v1/farmer/bank/verifications", params: { before_id: json["next_before_id"] }, headers: @headers
    rest = JSON.parse(response.body)["verifications"]
    assert_equal 2, rest.size
    assert_includes rest.map { |r| r["account_number"] }, "111111111111", "the Jeevika Jankar's check for this farmer is included"
  end
end
