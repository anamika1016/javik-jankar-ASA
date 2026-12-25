require "test_helper"

class AsaApiClientTest < ActiveSupport::TestCase
  setup do
    @original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    @original_setting = AsaApiClient.method(:setting)
    @original_start = Net::HTTP.method(:start)
    @settings = { username: "test-user", otp_code: "test-otp" }
    settings = @settings
    AsaApiClient.define_singleton_method(:setting) { |key| settings[key] }
    @responses = []
    @requests = []
    responses, requests = @responses, @requests
    http = Object.new
    http.define_singleton_method(:request) do |request|
      requests << request
      raise "Unexpected outbound request" if responses.empty?
      responses.shift
    end
    Net::HTTP.define_singleton_method(:start) { |*args, **kwargs, &block| block.call(http) }
    @uri = URI("https://asa.ploughmanagro.com/api/farmers/get_farmers.json?village_id=5558")
  end

  teardown do
    AsaApiClient.define_singleton_method(:setting, @original_setting)
    AsaApiClient.private_class_method(:setting)
    Net::HTTP.define_singleton_method(:start, @original_start)
    Rails.cache = @original_cache
  end

  def response(status, payload)
    klass = status == 200 ? Net::HTTPOK : Net::HTTPUnauthorized
    value = klass.new("1.1", status.to_s, "test")
    value.define_singleton_method(:body) { payload.is_a?(String) ? payload : JSON.generate(payload) }
    value
  end

  def token(value)
    response(200, access_token: value, expires_in: 120)
  end

  test "OAuth request uses supplied JSON contract and caches Bearer token" do
    @responses.concat([token("first-token"), response(200, count: 12), response(200, count: 12)])
    2.times { assert_equal "200", AsaApiClient.get(@uri).code }
    assert_equal "/oauth/token", @requests.first.path
    assert_equal({ "username" => "test-user", "otp_code" => "test-otp", "grant_type" => "password" }, JSON.parse(@requests.first.body))
    assert_equal "application/json", @requests.first["Content-Type"]
    assert_equal ["Bearer first-token", "Bearer first-token"], @requests.drop(1).map { |request| request["Authorization"] }
    assert_empty @responses
  end

  test "401 renews token once and retries the farmer request" do
    @responses.concat([token("expired"), response(401, error: "expired"), token("renewed"), response(200, count: 12)])
    assert_equal "200", AsaApiClient.get(@uri).code
    assert_equal ["Bearer expired", "Bearer renewed"], @requests.grep(Net::HTTP::Get).map { |request| request["Authorization"] }
    assert_equal 2, @requests.grep(Net::HTTP::Post).size
    assert_empty @responses
  end

  test "invalid OTP does not cache a token or call the farmer endpoint" do
    @responses << response(401, error: "invalid_otp")
    assert_raises(AsaApiClient::AuthenticationError) { AsaApiClient.get(@uri) }
    assert_equal 1, @requests.size
    assert_nil Rails.cache.read(AsaApiClient::TOKEN_CACHE_KEY)
  end

  test "expired cache obtains a fresh token before requesting farmers" do
    @responses.concat([token("first"), token("second")])
    assert_equal "first", AsaApiClient.access_token
    travel 89.seconds do
      assert_equal "first", AsaApiClient.access_token
    end
    travel 91.seconds do
      assert_equal "second", AsaApiClient.access_token
    end
    assert_equal 2, @requests.size
  end

  test "invalid token response is reported without exposing credentials" do
    @responses << response(200, "<html>Unavailable</html>")
    error = assert_raises(AsaApiClient::AuthenticationError) { AsaApiClient.get(@uri) }
    assert_match(/invalid response/, error.message)
    refute_includes error.message, @settings[:otp_code]
  end

  test "a repeatedly rejected token stops after one refresh" do
    @responses.concat([token("first"), response(401, error: "expired"), token("second"), response(401, error: "expired")])
    assert_raises(AsaApiClient::AuthenticationError) { AsaApiClient.get(@uri) }
    assert_equal 4, @requests.size
  end
end
