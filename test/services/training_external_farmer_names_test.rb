require "test_helper"

class TrainingExternalFarmerNamesTest < ActiveSupport::TestCase
  setup do
    @cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    @original_get = AsaApiClient.method(:get)
    @requests = []
    @responses = []
    requests, responses = @requests, @responses
    AsaApiClient.define_singleton_method(:get) do |uri, **|
      requests << uri.dup
      raise "Unexpected farmer API request" if responses.empty?
      responses.shift
    end
    @village = "remote-village"
    @id = "MPJH-REMOTE-001"
    @cache_key = ["training-village-farmer-details-v2", @village]
    @api = FarmerTargetApi.new(current_app_user: { "user_type" => "admin" }, module_slug: "training-form")
  end

  teardown do
    AsaApiClient.define_singleton_method(:get, @original_get)
    Rails.cache = @cache
  end

  def response(code: 200, count: 1)
    value = (code == 200 ? Net::HTTPOK : Net::HTTPServiceUnavailable).new("1.1", code.to_s, "test")
    payload = { success: code == 200, count: count, data: [{
      farmer: { farmer_unique_id: @id, farmer_name: "Remote Farmer", father_husband_name: "Remote Father", tracenet_id: "TR-001" },
      address: { village: "Remote Village" }
    }] }
    value.define_singleton_method(:body) { JSON.generate(payload) }
    value
  end

  test "web hydrates mapped external ids through authenticated farmer client" do
    @responses << response
    controller = ModulesController.new
    target = Struct.new(:village_id).new(@village)
    row = controller.send(:resolve_target_farmer_details, target, [@id]).sole
    assert_equal "Remote Farmer", row[:farmer_name]
    assert_equal "Remote Father", row[:father_name]
    assert_equal "Remote Village", row[:village_name]
    assert_equal "TR-001", row[:tracenet_no]
    assert_equal false, row[:record_missing]
    assert_equal "detail", URI.decode_www_form(@requests.sole.query).to_h["data_type"]
  end

  test "API reads the same authenticated names and shares the successful cache with web" do
    @responses << response
    rows = @api.send(:resolve_live_farmer_details, [@id], [@id], [@village])
    assert_equal "Remote Farmer", rows.sole[:farmer_name]
    assert rows.sole[:is_target]
    web = ModulesController.new.send(:village_external_farmer_details, [@village])
    assert_equal "Remote Farmer", web.fetch(@id)[:farmer_name]
    assert_equal 1, @requests.size
  end

  test "failed web and API requests never cache missing farmer names" do
    @responses << response(code: 503)
    assert_empty ModulesController.new.send(:village_external_farmer_details, [@village])
    refute Rails.cache.exist?(@cache_key)
    @responses << response(code: 503)
    assert_empty @api.send(:external_village_farmer_details, [@village])
    refute Rails.cache.exist?(@cache_key)
    @responses << response
    names = ModulesController.new.send(:village_external_farmer_details, [@village])
    assert_equal "Remote Farmer", names.fetch(@id)[:farmer_name]
  end

  test "a failed later page does not cache incomplete names on web or API" do
    @responses.concat([response(count: 2), response(code: 503)])
    assert_empty ModulesController.new.send(:village_external_farmer_details, [@village])
    refute Rails.cache.exist?(@cache_key)
    @responses.concat([response(count: 2), response(code: 503)])
    assert_empty @api.send(:external_village_farmer_details, [@village])
    refute Rails.cache.exist?(@cache_key)
  end
end
