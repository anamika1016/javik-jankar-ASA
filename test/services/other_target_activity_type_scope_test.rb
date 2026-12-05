require "test_helper"

# The three Farmer Target entry forms divide the targets between them by the
# Target Type their activity is set up with, and no target may appear on two of
# them. The web screens do this and are the reference; these tests pin that the
# mobile API splits them the same way.
#
#   Training Form             -> "Training"          (and anything unset)
#   Other Target              -> "Other"
#   Other Target with Farmer  -> "Other with Farmer"
class OtherTargetActivityTypeScopeTest < ActiveSupport::TestCase
  ADMIN = { "user_type" => "admin", "name" => "Adm", "id" => "1" }.freeze

  setup do
    @vrp = Vrp.create!(
      name: "ARUN MAJHI", father_husband_name: "F", gender: :male,
      date_of_birth: Date.new(1990, 1, 1), date_of_joining: Date.current,
      aadhar_no: "661234567890", account_no: "6612345678", bank_name: "B",
      branch: "Br", ifsc_code: "TEST0123456", address: "A",
      mobile_no: "7681045611", email: "arun_other@example.com",
      experience_in_years: 1, office_detail_id: 0, to_office_detail_id: 0,
      vrp_type_ids: [1], gram_panchayat_ids: [1], village_ids: [1],
      is_active: true, is_deleted: false, status: 55, password: "secret",
      user_name: "arun_other", fcoc: "FCO-Bhawanipatna"
    )

    activity_group("RPLC Extension", "Training")
    activity_group("ICS-Doc", "Other")
    activity_group("ASA 360", "Other with Farmer")
  end

  def activity_group(name, type)
    ModuleRecord.create!(module_slug: "add-activity-group", data: {
      "main_activity_name" => name, "main_activity_type" => type, "status" => "Active"
    })
  end

  def target(main_activity, sub_activity)
    TargetMapping.create!(
      vrp_id: @vrp.id, fco_id: "15", fco_name: "Bhawanipatna - FCO",
      ics_id: "9", ics_name: "Lanjigarh",
      village_id: "11", village_name: "Kiding",
      month_name: "December", main_activity_name: main_activity,
      activity_name: sub_activity, target_quantity: 50, afl_ids: "[]"
    )
  end

  def activities_for(slug)
    api = FarmerTargetApi.new(current_app_user: ADMIN, module_slug: slug)
    method = slug == "training-form" ? :training_target_mappings : :seed_distribution_target_mappings
    api.send(method).map { |mapping| mapping[:main_activity] }
  end

  def months_for(slug)
    api = FarmerTargetApi.new(current_app_user: ADMIN, module_slug: slug)
    method = slug == "training-form" ? :training_target_month_names : :seed_distribution_target_month_names
    api.send(method)
  end

  def seed_all_three
    target("RPLC Extension", "Farmer's Training_Decent work")
    target("ICS-Doc", "ICS-Document collection")
    target("ASA 360", "Farmer Registration")
  end

  test "Training Form offers only the Training target" do
    seed_all_three

    assert_equal ["RPLC Extension"], activities_for("training-form")
  end

  test "Other Target offers only the Other target" do
    seed_all_three

    assert_equal ["ICS-Doc"], activities_for("other-target")
  end

  test "Other Target with Farmer offers only its own target" do
    seed_all_three

    assert_equal ["ASA 360"], activities_for("other-target-with-farmer")
  end

  test "December Other targets resolve legacy activity setup labels like the web" do
    ModuleRecord.create!(module_slug: "add-vrp-activity", data: {
      "group_name" => "ICS-Doc", "vrp_activity_name" => "Legacy document collection", "status" => "Active"
    })
    # Older mappings can carry the sub-activity label in the main field.
    mapping = target("Legacy document collection", "Legacy document collection")
    api = FarmerTargetApi.new(current_app_user: ADMIN, module_slug: "other-target")

    options = api.form_options(filters: { month: "December", jeevika_jankar_id: @vrp.id })

    assert_equal [mapping.id.to_s], options[:target_mappings].map { |row| row[:target_mapping_id] }
    assert_equal ["Lanjigarh"], options[:target_mappings].map { |row| row[:ics] }
    assert_includes options[:months], "December"
    assert_empty activities_for("other-target-with-farmer")
  end

  # Nothing may fall through the gaps and nothing may be claimed twice.
  test "each target lands on exactly one form" do
    seed_all_three

    offered = %w[training-form other-target other-target-with-farmer]
      .flat_map { |slug| activities_for(slug) }

    assert_equal %w[ASA\ 360 ICS-Doc RPLC\ Extension], offered.sort
    assert_equal offered.uniq, offered, "a target was offered on more than one form"
  end

  test "an activity with no setup row belongs to the Training Form alone" do
    target("Unlisted Activity", "Some Sub Activity")

    assert_includes activities_for("training-form"), "Unlisted Activity"
    assert_not_includes activities_for("other-target"), "Unlisted Activity"
    assert_not_includes activities_for("other-target-with-farmer"), "Unlisted Activity"
  end

  test "the month list follows the same split" do
    seed_all_three

    assert_includes months_for("training-form"), "December"
    assert_includes months_for("other-target"), "December"
    assert_includes months_for("other-target-with-farmer"), "December"
  end

  test "a month holding only an Other target reaches only the Other forms" do
    target("ICS-Doc", "ICS-Document collection")

    assert_not_includes months_for("training-form"), "December",
      "December holds no Training target, so the Training Form must not list it"
    assert_includes months_for("other-target"), "December"
  end

  test "a month holding only a Training target reaches only the Training Form" do
    target("RPLC Extension", "Farmer's Training_Decent work")

    assert_includes months_for("training-form"), "December"
    assert_not_includes months_for("other-target"), "December"
    assert_not_includes months_for("other-target-with-farmer"), "December"
  end
end
