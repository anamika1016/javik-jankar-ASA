require "test_helper"

# End to end over the real endpoints: the three Farmer Target entry forms are
# told apart by the Target Type their activity is set up with, and a target
# belongs to exactly one of them. The service-level tests pin the split; this
# one proves it survives the whole request, for a Jeevika Jankar login - which
# is what the Android app actually sends.
class Api::V1::ThreeFormTargetTypeSplitTest < ActionDispatch::IntegrationTest
  MONTH = "December".freeze

  setup do
    @jj = Vrp.create!(
      name: "ARUN MAJHI", father_husband_name: "F", gender: :male,
      date_of_birth: Date.new(1990, 1, 1), date_of_joining: Date.current,
      aadhar_no: "881234567890", account_no: "8812345678", bank_name: "B",
      branch: "Br", ifsc_code: "TEST0123456", address: "A",
      mobile_no: "7681045613", email: "arun_split@example.com",
      experience_in_years: 1, office_detail_id: 0, to_office_detail_id: 0,
      vrp_type_ids: [1], gram_panchayat_ids: [1], village_ids: [1],
      is_active: true, is_deleted: false, status: 55, password: "secret",
      user_name: "arun_split", fcoc: "FCO-Bhawanipatna",
      agreement_accepted_at: Time.current
    )
    post api_v1_jeevika_jankar_login_path,
      params: { login: "arun_split", password: "secret" }, as: :json
    @token = response.parsed_body["token"]
    assert @token.present?, "the Jeevika Jankar could not sign in"

    activity_group("RPLC Extension", "Training")
    activity_group("ICS-Doc", "Other")
    activity_group("ASA 360", "Other with Farmer")

    @farmer = Afl.create!(fco_id: "15", fco: "Bhawanipatna - FCO", ics_id: "9",
      ics_name: "Lanjigarh", farmer_name: "Kiding Farmer",
      village_id: "11", village_name: "Kiding")

    target("RPLC Extension", "Farmer's Training_Decent work")
    target("ICS-Doc", "ICS-Document collection")
    target("ASA 360", "Farmer Registration")
  end

  def activity_group(name, type)
    ModuleRecord.create!(module_slug: "add-activity-group", data: {
      "main_activity_name" => name, "main_activity_type" => type, "status" => "Active"
    })
  end

  def target(main_activity, sub_activity)
    TargetMapping.create!(
      vrp_id: @jj.id, fco_id: "15", fco_name: "Bhawanipatna - FCO",
      ics_id: "9", ics_name: "Lanjigarh",
      village_id: "11", village_name: "Kiding",
      month_name: MONTH, main_activity_name: main_activity,
      activity_name: sub_activity, target_quantity: 50,
      afl_ids: [@farmer.id.to_s]
    )
  end

  def auth_headers
    { "Authorization" => "Bearer #{@token}" }
  end

  def get_json(path, params = {})
    get path, params: params, headers: auth_headers, as: :json
    assert_response :success, "#{path} failed: #{response.body[0, 200]}"
    response.parsed_body
  end

  def activities_from_form_options(path)
    body = get_json(path)
    Array(body.dig("options", "target_mappings")).map { |row| row["main_activity"] }
  end

  # --- form-options: the target picker -------------------------------------

  test "Training Form offers only its own Target Type" do
    assert_equal ["RPLC Extension"],
      activities_from_form_options("/api/v1/training-forms/form-options")
  end

  test "Other Target offers only its own Target Type" do
    assert_equal ["ICS-Doc"],
      activities_from_form_options("/api/v1/other-targets/form-options")
  end

  test "Other Target with Farmer offers only its own Target Type" do
    assert_equal ["ASA 360"],
      activities_from_form_options("/api/v1/other-target-with-farmers/form-options")
  end

  test "each target reaches exactly one of the three forms" do
    offered = [
      "/api/v1/training-forms/form-options",
      "/api/v1/other-targets/form-options",
      "/api/v1/other-target-with-farmers/form-options"
    ].flat_map { |path| activities_from_form_options(path) }

    assert_equal ["ASA 360", "ICS-Doc", "RPLC Extension"], offered.sort
    assert_equal offered.uniq, offered, "a target reached more than one form"
  end

  # The alternate path the app may call must answer the same way.
  test "the training-form-list path splits the same way" do
    assert_equal ["RPLC Extension"],
      activities_from_form_options("/api/v1/training-form-list/form-options")
  end

  # --- the other screens the app reads -------------------------------------

  test "form-data keeps the same split" do
    body = get_json("/api/v1/training-forms/form-data")

    assert_equal ["RPLC Extension"],
      Array(body["target_mappings"]).map { |row| row["main_activity"] }
    assert_equal ["RPLC Extension"], Array(body.dig("options", "main_activities"))
  end

  test "the month list only holds months a Training target falls in" do
    body = get_json("/api/v1/training-forms/months")

    assert_includes body["months"].map { |row| row["name"] }, MONTH
  end

  test "mapped-farmers reports only the Training target" do
    body = get_json("/api/v1/training-forms/mapped-farmers", month: MONTH)

    assert_equal 1, Array(body["target_mapping_ids"]).size,
      "an Other target was consulted for the Training Form's farmers"
  end

  # Every Training target returned must say so, whichever screen asked.
  test "no returned Training mapping carries another Target Type" do
    body = get_json("/api/v1/training-forms/form-options")
    types = Array(body.dig("options", "target_mappings")).map { |row| row["main_activity_type"] }

    assert_equal ["Training"], types.uniq
  end
end
