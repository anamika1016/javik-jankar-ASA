require "test_helper"

# The target list is not the only place the Training Form reads targets. The
# farmer endpoints look targets up from loose filters - a month and a village,
# not one target id - and the save path works out which farmers are still
# pending the same way. Both read every target in that village, so an Other
# target standing in the same village was lending its farmers to the Training
# Form. The web reaches its farmers through explicit target ids and never had
# the hole; these tests pin that the API now splits them the same way.
class TrainingFarmerSourceScopeTest < ActiveSupport::TestCase
  ADMIN = { "user_type" => "admin", "name" => "Adm", "id" => "1" }.freeze
  MONTH = "December".freeze
  VILLAGE = "Kiding".freeze

  setup do
    @vrp = Vrp.create!(
      name: "ARUN MAJHI", father_husband_name: "F", gender: :male,
      date_of_birth: Date.new(1990, 1, 1), date_of_joining: Date.current,
      aadhar_no: "771234567890", account_no: "7712345678", bank_name: "B",
      branch: "Br", ifsc_code: "TEST0123456", address: "A",
      mobile_no: "7681045612", email: "arun_src@example.com",
      experience_in_years: 1, office_detail_id: 0, to_office_detail_id: 0,
      vrp_type_ids: [1], gram_panchayat_ids: [1], village_ids: [1],
      is_active: true, is_deleted: false, status: 55, password: "secret",
      user_name: "arun_src", fcoc: "FCO-Bhawanipatna"
    )

    activity_group("RPLC Extension", "Training")
    activity_group("ICS-Doc", "Other")

    @training_farmer = farmer("Training Farmer")
    @other_farmer = farmer("Other Farmer")
  end

  def activity_group(name, type)
    ModuleRecord.create!(module_slug: "add-activity-group", data: {
      "main_activity_name" => name, "main_activity_type" => type, "status" => "Active"
    })
  end

  def farmer(name)
    Afl.create!(farmer_name: name, village_id: "11", village_name: VILLAGE,
      ics_id: "9", ics_name: "Lanjigarh", fco_id: "15", fco: "Bhawanipatna - FCO")
  end

  def target(main_activity, sub_activity, farmer_ids)
    TargetMapping.create!(
      vrp_id: @vrp.id, fco_id: "15", fco_name: "Bhawanipatna - FCO",
      ics_id: "9", ics_name: "Lanjigarh",
      village_id: "11", village_name: VILLAGE,
      month_name: MONTH, main_activity_name: main_activity,
      activity_name: sub_activity, target_quantity: 50,
      afl_ids: farmer_ids.map(&:to_s).to_json
    )
  end

  def seed_both
    @training_target = target("RPLC Extension", "Farmer's Training_Decent work",
      [@training_farmer.id])
    @other_target = target("ICS-Doc", "ICS-Document collection", [@other_farmer.id])
  end

  def api(exclude_record_id: nil)
    FarmerTargetApi.new(current_app_user: ADMIN, module_slug: "training-form",
      exclude_record_id: exclude_record_id)
  end

  # /training-forms/mapped-farmers and /training-forms/farmers
  test "the farmer endpoints do not return an Other target's farmers" do
    seed_both

    result = api.live_training_farmers("month" => MONTH, "village" => VILLAGE)
    names = Array(result[:farmers]).map { |farmer| farmer[:farmer_name] }

    assert_includes names, "Training Farmer"
    assert_not_includes names, "Other Farmer",
      "a farmer mapped to an Other target was offered on the Training Form"
  end

  test "the farmer endpoints report only the Training target ids" do
    seed_both

    result = api.live_training_farmers("month" => MONTH, "village" => VILLAGE)

    assert_equal [@training_target.id.to_s], Array(result[:target_mapping_ids])
  end

  test "a village with no Other target is unaffected" do
    @training_target = target("RPLC Extension", "Farmer's Training_Decent work",
      [@training_farmer.id, @other_farmer.id])

    result = api.live_training_farmers("month" => MONTH, "village" => VILLAGE)
    names = Array(result[:farmers]).map { |farmer| farmer[:farmer_name] }

    assert_includes names, "Training Farmer"
    assert_includes names, "Other Farmer",
      "both farmers belong to the Training target here and must both be offered"
  end

  # The save path: which farmers a training record may claim.
  def pending_names(data, **kwargs)
    ids = api(**kwargs).send(:pending_training_farmer_ids_for, data)
    Afl.where(id: Array(ids)).pluck(:farmer_name)
  end

  test "a save may not claim a farmer that belongs to an Other target" do
    seed_both

    names = pending_names(
      "month" => MONTH, "gram_name" => VILLAGE, "main_activity_type" => "Training",
      "main_activity" => ["RPLC Extension", "ICS-Doc"],
      "sub_activity" => ["Farmer's Training_Decent work", "ICS-Document collection"]
    )

    assert_includes names, "Training Farmer"
    assert_not_includes names, "Other Farmer",
      "the save path let a training record claim an Other target's farmer"
  end

  test "the save path still finds its own Training farmers" do
    seed_both

    names = pending_names(
      "month" => MONTH, "gram_name" => VILLAGE, "main_activity_type" => "Training",
      "main_activity" => "RPLC Extension",
      "sub_activity" => "Farmer's Training_Decent work"
    )

    assert_equal ["Training Farmer"], names
  end

  # An activity nobody set up still counts as Training, as everywhere else.
  test "a farmer under an activity with no setup row is still claimable" do
    unlisted = farmer("Unlisted Farmer")
    target("Unlisted Activity", "Some Sub Activity", [unlisted.id])

    names = pending_names(
      "month" => MONTH, "gram_name" => VILLAGE, "main_activity_type" => "Training",
      "main_activity" => "Unlisted Activity", "sub_activity" => "Some Sub Activity"
    )

    assert_includes names, "Unlisted Farmer"
  end

  # Editing a record saved against an Other target must still show its farmers,
  # the same exception the target list makes.
  test "an edit still sees the farmers of the target it was saved against" do
    seed_both
    record = ModuleRecord.create!(module_slug: "training-form", data: {
      "month" => MONTH, "target_mapping_id" => @other_target.id.to_s
    })

    result = api(exclude_record_id: record.id.to_s)
      .live_training_farmers("month" => MONTH, "village" => VILLAGE)
    names = Array(result[:farmers]).map { |farmer| farmer[:farmer_name] }

    assert_includes names, "Other Farmer",
      "the record's own farmers vanished while editing it"
  end
end
