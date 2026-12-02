require "test_helper"

class SessionsControllerTest < ActionDispatch::IntegrationTest
  test "public login retains its controls without preloading unused application controllers" do
    get root_path
    assert_response :success
    assert_select 'form[action=?][data-turbo=false]', login_path
    assert_select 'input[name=login]', 1
    assert_select 'input[type=password][name=password]', 1
    assert_select '[data-password-toggle]', 1
    assert_select 'a[href=?]', forgot_password_path
    preloads = css_select('link[rel=modulepreload]').map { |node| node['href'] }
    assert preloads.any? { |path| path.include?('password_toggles') }
    refute preloads.any? { |path| path.include?('stimulus') || path.include?('/controllers/') }
  end

  test "login explains unknown username inactive account and pending approval" do
    post login_path, params: { login: "unknown_login_#{SecureRandom.hex(8)}", password: "wrong" }
    assert_equal "Username not found. Please check your username.", flash[:alert]

    vrp = create_vrp(user_name: "login_reason_jj", password: "secret", is_active: false)
    post login_path, params: { login: vrp.user_name, password: "secret" }
    assert_equal "Your account is inactive. Please contact your administrator.", flash[:alert]

    vrp.update_columns(is_active: true, status: 25)
    post login_path, params: { login: vrp.user_name, password: "secret" }
    assert_includes flash[:alert], "not Final Approved"

    user = User.create!(user_name: "login_reason_user", password: "secret", status: "Inactive")
    post login_path, params: { login: user.user_name, password: "secret" }
    assert_equal "Your account is inactive. Please contact your administrator.", flash[:alert]
  end

  test "missing username and password report both required fields" do
    assert_equal "Username and password are required.", AppUserAuthenticator.failure_message(login: "", password: "")
    assert_equal "Username is required.", AppUserAuthenticator.failure_message(login: "", password: "secret")
    assert_equal "Password is required.", AppUserAuthenticator.failure_message(login: "jj", password: "")
  end

  test "JJ must be final approved as well as active to log in" do
    vrp = create_vrp(user_name: "pending_jj", password: "secret", status: 25, agreement_accepted_at: Time.current)
    [25, 30, 31, 32, 99].each do |status|
      vrp.update_columns(status: status)
      assert_nil AppUserAuthenticator.authenticate(login: vrp.user_name, password: "secret")
      assert_nil AppUserAuthenticator.authenticate_vrp(login: vrp.user_name, password: "secret")
    end
    vrp.update_columns(status: 55)
    post login_path, params: { login: vrp.user_name, password: "secret" }
    assert_redirected_to dashboard_path
    token = ApiAuthToken.encode(vrp)
    assert_equal vrp, ApiAuthToken.find_user(token)
    vrp.update_columns(status: 25)
    assert_nil ApiAuthToken.find_user(token)
    get dashboard_path
    assert_redirected_to login_path
  end

  test "inactive user loses an existing web session and API token" do
    user = User.create!(user_name: "deactivated_user", password: "secret", status: "Active")
    post login_path, params: { login: user.user_name, password: "secret" }
    assert_redirected_to dashboard_path
    token = ApiAuthToken.encode(user)
    assert_equal user, ApiAuthToken.find_user(token)
    user.update!(status: "Inactive")
    assert_nil ApiAuthToken.find_user(token)
    assert_nil AppUserAuthenticator.authenticate(login: user.user_name, password: "secret")
    get dashboard_path
    assert_redirected_to login_path
  end

  test "JJ login matches legacy usernames with surrounding spaces and mixed case" do
    vrp = create_vrp(user_name: " Padded_JJ ", password: "secret", agreement_accepted_at: Time.current)

    post login_path, params: { login: "padded_jj", password: "secret" }

    assert_redirected_to dashboard_path
    assert_equal vrp, AppUserAuthenticator.authenticate_vrp(login: "PADDED_JJ", password: "secret")
    assert_nil AppUserAuthenticator.authenticate_vrp(login: "PADDED_JJ", password: "wrong")
    vrp.update!(is_active: false)
    assert_nil AppUserAuthenticator.authenticate_vrp(login: "PADDED_JJ", password: "secret")
  end

  test "user login matches legacy usernames with surrounding spaces" do
    user = User.create!(user_name: " Padded_User ", password: "secret", status: "Active")

    post login_path, params: { login: "padded_user", password: "secret" }

    assert_redirected_to dashboard_path
    assert_equal user, AppUserAuthenticator.authenticate(login: "PADDED_USER", password: "secret")
    assert_nil AppUserAuthenticator.authenticate(login: "PADDED_USER", password: "wrong")
    user.update!(status: "Inactive")
    assert_nil AppUserAuthenticator.authenticate(login: "PADDED_USER", password: "secret")
  end

  test "module user login matches legacy usernames with surrounding spaces" do
    user = ModuleEntry.create!(module_slug: "new-user", data: {
      "user_name" => " Padded_Module_User ", "password" => "secret", "status" => "Active"
    })

    assert_equal user, AppUserAuthenticator.authenticate(login: "padded_module_user", password: "secret")
    assert_nil AppUserAuthenticator.authenticate(login: "padded_module_user", password: "wrong")
  end

  test "login page uses normal navigation while preserving the login form contract" do
    get login_path

    assert_response :success
    assert_select "form.login-form[action='#{login_path}'][method='post'][data-turbo='false']"
    assert_select "input[name='login'][required]"
    assert_select "input[name='password'][required]"
    assert_select "input[type='submit'][value='GO!']"
    assert_select "script[type='module']", text: 'import "login"'
    importmap = JSON.parse(css_select("script[type='importmap']").first.text).fetch("imports")
    assert importmap.key?("login"), "The login entry must resolve to a compiled asset"
    assert importmap.key?("password_toggles"), "The shared password module must resolve to a compiled asset"
    assert_select "link[rel='modulepreload'][href*='/layout-']", count: 0
    assert_select "link[rel='modulepreload'][href*='/assets/application-']", count: 0
  end

  test "vrp must accept agreement on first login" do
    village = ModuleRecord.create!(
      module_slug: "village-master",
      data: { "village_name" => "Test Village", "status" => "Active" }
    )
    vrp = create_vrp(user_name: "first_vrp", password: "secret", village_ids: [village.id.to_s])

    post login_path, params: { login: "first_vrp", password: "secret" }

    assert_redirected_to vrp_agreement_path
    assert_nil vrp.reload.agreement_accepted_at

    get vrp_agreement_path
    assert_response :success
    assert_includes response.body, "Name"
    assert_includes response.body, "Test Village"
    assert_includes response.body, "Mobile Number"
    assert_includes response.body, "Digital Signature"

    post vrp_agreement_path, params: { decision: "agree" }

    assert_response :unprocessable_entity
    assert_includes response.body, "Please sign before accepting the declaration."
    assert_nil vrp.reload.agreement_accepted_at

    post vrp_agreement_path, params: { decision: "agree", signature_data: "data:image/png;base64,signature" }

    assert_redirected_to dashboard_path
    assert vrp.reload.agreement_accepted_at.present?
    assert vrp.reload.agreement_signature_data.present?
  end

  test "vrp login remains blocked when agreement is declined" do
    vrp = create_vrp(user_name: "decline_vrp", password: "secret")

    post login_path, params: { login: "decline_vrp", password: "secret" }
    post vrp_agreement_path, params: { decision: "decline" }

    assert_redirected_to login_path
    assert_nil vrp.reload.agreement_accepted_at
  end

  test "vrp with accepted agreement logs in directly" do
    create_vrp(user_name: "accepted_vrp", password: "secret", agreement_accepted_at: Time.current)

    post login_path, params: { login: "accepted_vrp", password: "secret" }

    assert_redirected_to dashboard_path
  end

  test "invalid credentials redirect back to login with friendly error" do
    create_vrp(user_name: "wrong_password_vrp", password: "secret", agreement_accepted_at: Time.current)

    post login_path, params: { login: "wrong_password_vrp", password: "bad-secret" }

    assert_redirected_to login_path
    follow_redirect!
    assert_response :success
    assert_includes response.body, "Incorrect password. Please try again."
  end

  test "forgot password otp api returns json success" do
    create_vrp(user_name: "otp_vrp", password: "secret", agreement_accepted_at: Time.current)
    with_otp_delivery_result(OtpSmsSender::Result.new(success: true, message: "Gateway accepted OTP request.")) do
      post send_forgot_password_otp_path, params: { username: "otp_vrp" }, as: :json
    end

    assert_response :success
    assert_equal true, response.parsed_body["success"]
    assert_equal "OTP sent to registered mobile number.", response.parsed_body["message"]
  end

  test "forgot password otp api returns json failure when sms gateway fails" do
    create_vrp(user_name: "gateway_fail_vrp", password: "secret", agreement_accepted_at: Time.current)
    with_otp_delivery_result(OtpSmsSender::Result.new(success: false, message: "Net::ReadTimeout: timed out")) do
      post send_forgot_password_otp_path, params: { username: "gateway_fail_vrp" }, as: :json
    end

    assert_response :unprocessable_entity
    assert_equal false, response.parsed_body["success"]
    assert_equal "OTP could not be sent. Net::ReadTimeout: timed out. Please try again.", response.parsed_body["message"]
    assert_equal "Net::ReadTimeout: timed out", response.parsed_body.dig("sms", "message")
  end

  test "deactivated JJ is logged out on the next request" do
    vrp = create_vrp(user_name: "active_session_jj", password: "secret", agreement_accepted_at: Time.current)
    post login_path, params: { login: vrp.user_name, password: "secret" }
    assert_redirected_to dashboard_path

    vrp.update!(is_active: false)
    get dashboard_path

    assert_redirected_to login_path
    follow_redirect!
    assert_includes response.body, "Please login first."
  end

  private

  # Minitest 6 does not bundle Minitest::Mock. Keep gateway calls isolated
  # with a plain test double, while checking delivery was attempted once.
  def with_otp_delivery_result(result)
    original = OtpSmsSender.method(:new)
    calls = 0
    sender = Object.new
    sender.define_singleton_method(:deliver) { calls += 1; result }
    OtpSmsSender.define_singleton_method(:new) { |*| sender }
    yield
    assert_equal 1, calls
  ensure
    OtpSmsSender.define_singleton_method(:new, original) if original
  end

  def create_vrp(attributes = {})
    defaults = {
      name: "Test VRP",
      father_husband_name: "Test Father",
      gender: :male,
      date_of_birth: Date.new(1990, 1, 1),
      date_of_joining: Date.current,
      aadhar_no: "123456789012",
      account_no: "1234567890",
      bank_name: "Test Bank",
      branch: "Test Branch",
      ifsc_code: "TEST0123456",
      address: "Test Address",
      mobile_no: "9876543210",
      email: "vrp#{SecureRandom.hex(4)}@example.com",
      experience_in_years: 1,
      office_detail_id: 0,
      to_office_detail_id: 0,
      vrp_type_ids: [1],
      gram_panchayat_ids: [1],
      village_ids: [1],
      is_active: true,
      status: 55,
      is_deleted: false
    }

    Vrp.create!(defaults.merge(attributes))
  end
end
