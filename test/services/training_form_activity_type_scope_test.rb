require "test_helper"

# The Training Form reports Training activities. The web form has always said
# so - build_training_target_mappings keeps a target only when its activity is
# set up as a Training type - but the mobile API built its own list and left
# that check out, so a Jeevika Jankar opening Training Form on the app was
# offered ICS-Doc, ASA 360 and Farmers WhatsApp Groups, which belong to the
# Other Target screens. The months list had the same hole.
class TrainingFormActivityTypeScopeTest < ActiveSupport::TestCase
  ADMIN = { "user_type" => "admin", "name" => "Adm", "id" => "1" }.freeze

  setup do
    @vrp = Vrp.create!(
      name: "ARUN MAJHI", father_husband_name: "F", gender: :male,
      date_of_birth: Date.new(1990, 1, 1), date_of_joining: Date.current,
      aadhar_no: "551234567890", account_no: "5512345678", bank_name: "B",
      branch: "Br", ifsc_code: "TEST0123456", address: "A",
      mobile_no: "7681045610", email: "arun_majhi@example.com",
      experience_in_years: 1, office_detail_id: 0, to_office_detail_id: 0,
      vrp_type_ids: [1], gram_panchayat_ids: [1], village_ids: [1],
      is_active: true, is_deleted: false, status: 55, password: "secret",
      user_name: "arun_majhi", fcoc: "FCO-Bhawanipatna"
    )

    activity_group("RPLC Extension", "Training")
    activity_group("Farmers' Training", "Training")
    activity_group("ICS-Doc", "Other")
    activity_group("ASA 360", "Other")
    activity_group("Farmers WhatsApp Groups", "Other")
  end

  def activity_group(name, type)
    ModuleRecord.create!(module_slug: "add-activity-group", data: {
      "main_activity_name" => name, "main_activity_type" => type, "status" => "Active"
    })
  end

  def target(main_activity, sub_activity, month: "December")
    TargetMapping.create!(
      vrp_id: @vrp.id, fco_id: "15", fco_name: "Bhawanipatna - FCO",
      ics_id: "9", ics_name: "Lanjigarh",
      village_id: "11", village_name: "Durvata, Kothasama, Madibandha",
      month_name: month, main_activity_name: main_activity,
      activity_name: sub_activity, target_quantity: 50, afl_ids: "[]"
    )
  end

  def api(exclude_record_id: nil)
    FarmerTargetApi.new(current_app_user: ADMIN, module_slug: "training-form",
      exclude_record_id: exclude_record_id)
  end

  def mapping_activities(**kwargs)
    api(**kwargs).send(:training_target_mappings).map { |mapping| mapping[:main_activity] }
  end

  test "an Other target is not offered on the Training Form" do
    target("RPLC Extension", "Farmer's Training_Decent work")
    target("ICS-Doc", "ICS-Document collection")

    activities = mapping_activities

    assert_not_includes activities, "ICS-Doc",
      "an Other activity was offered as a Training target"
  end

  test "every Other activity type is kept out" do
    target("Farmers' Training", "Harvesting & Post-Harvest Management")
    target("ICS-Doc", "ICS-Document collection")
    target("ASA 360", "Farmer Registration")
    target("Farmers WhatsApp Groups", "Village level farmers groups")

    assert_equal ["Farmers' Training"], mapping_activities
  end

  test "the Training targets are still all offered" do
    target("RPLC Extension", "Farmer's Training_Decent work")
    target("Farmers' Training", "Harvesting & Post-Harvest Management")

    activities = mapping_activities

    assert_includes activities, "RPLC Extension"
    assert_includes activities, "Farmers' Training"
    assert_equal 2, activities.size
  end

  # An activity nobody set up has no type to read. The form has always treated
  # that as Training; dropping it would empty the form wherever the activity
  # master is behind the targets.
  test "an activity with no setup row is still offered" do
    target("Unlisted Activity", "Some Sub Activity")

    assert_includes mapping_activities, "Unlisted Activity"
  end

  test "a month that holds only Other targets is not offered" do
    target("Farmers' Training", "Harvesting & Post-Harvest Management", month: "November")
    target("ICS-Doc", "ICS-Document collection", month: "December")

    months = api.send(:training_target_month_names)

    assert_includes months, "November"
    assert_not_includes months, "December",
      "December only holds an Other target, so it must not reach the Training Form"
  end

  test "a month holding a Training target is still offered" do
    target("RPLC Extension", "Farmer's Training_Decent work", month: "December")
    target("ICS-Doc", "ICS-Document collection", month: "December")

    assert_includes api.send(:training_target_month_names), "December"
  end

  # The web keeps the target a record was saved against even when it is not a
  # Training one, so the record stays editable. Without this an older record
  # saved against an Other target could never be edited again.
  test "the target an edited record is saved against is still offered" do
    other = target("ICS-Doc", "ICS-Document collection")
    record = ModuleRecord.create!(module_slug: "training-form", data: {
      "month" => "December", "target_mapping_id" => other.id.to_s,
      "main_activity" => "ICS-Doc", "sub_activity" => "ICS-Document collection"
    })

    assert_includes mapping_activities(exclude_record_id: record.id.to_s), "ICS-Doc",
      "the saved target vanished, so the record could not be edited against it"
  end

  test "editing one record does not reopen every Other target" do
    other = target("ICS-Doc", "ICS-Document collection")
    target("ASA 360", "Farmer Registration")
    record = ModuleRecord.create!(module_slug: "training-form", data: {
      "month" => "December", "target_mapping_id" => other.id.to_s
    })

    activities = mapping_activities(exclude_record_id: record.id.to_s)

    assert_includes activities, "ICS-Doc"
    assert_not_includes activities, "ASA 360",
      "an unrelated Other target came back while editing"
  end
end
