require "test_helper"

# The target list is not the only place the Training Form reads targets. The
# farmer endpoints look targets up from loose filters - a month, not one target
# id - and the save path works out which farmers are still pending the same
# way. Both gathered every target in the month, so an Other target pulled its
# own villages and its own mapped farmers into the Training Form. The web
# reaches its farmers through explicit target ids and never had the hole.
#
# The form deliberately offers every farmer the target's villages hold today,
# not only the mapped ones, so these tests are about which villages and which
# targets are consulted - not about narrowing the village itself.
class TrainingFarmerSourceScopeTest < ActiveSupport::TestCase
  ADMIN = { "user_type" => "admin", "name" => "Adm", "id" => "1" }.freeze
  MONTH = "December".freeze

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

    # Two villages, one farmer each.
    @kiding_farmer = farmer("Kiding Farmer", village_id: "11", village_name: "Kiding")
    @durvata_farmer = farmer("Durvata Farmer", village_id: "22", village_name: "Durvata")
  end

  def activity_group(name, type)
    ModuleRecord.create!(module_slug: "add-activity-group", data: {
      "main_activity_name" => name, "main_activity_type" => type, "status" => "Active"
    })
  end

  def farmer(name, village_id:, village_name:)
    Afl.create!(farmer_name: name, village_id: village_id, village_name: village_name,
      ics_id: "9", ics_name: "Lanjigarh", fco_id: "15", fco: "Bhawanipatna - FCO")
  end

  # afl_ids is serialized as JSON by the model, so it takes a real array.
  def target(main_activity, sub_activity, village_id:, village_name:, farmer_ids: [])
    TargetMapping.create!(
      vrp_id: @vrp.id, fco_id: "15", fco_name: "Bhawanipatna - FCO",
      ics_id: "9", ics_name: "Lanjigarh",
      village_id: village_id, village_name: village_name,
      month_name: MONTH, main_activity_name: main_activity,
      activity_name: sub_activity, target_quantity: 50,
      afl_ids: farmer_ids.map(&:to_s)
    )
  end

  def training_target
    @training_target ||= target("RPLC Extension", "Farmer's Training_Decent work",
      village_id: "11", village_name: "Kiding", farmer_ids: [@kiding_farmer.id])
  end

  def other_target
    @other_target ||= target("ICS-Doc", "ICS-Document collection",
      village_id: "22", village_name: "Durvata", farmer_ids: [@durvata_farmer.id])
  end

  def api(exclude_record_id: nil)
    FarmerTargetApi.new(current_app_user: ADMIN, module_slug: "training-form",
      exclude_record_id: exclude_record_id)
  end

  def farmers_for(exclude_record_id: nil)
    api(exclude_record_id: exclude_record_id).live_training_farmers("month" => MONTH)
  end

  # --- /training-forms/mapped-farmers and /training-forms/farmers -----------

  test "an Other target's village is not pulled into the Training Form" do
    training_target
    other_target

    names = Array(farmers_for[:farmers]).map { |farmer| farmer[:farmer_name] }

    assert_includes names, "Kiding Farmer"
    assert_not_includes names, "Durvata Farmer",
      "a village that only an Other target covers was offered on the Training Form"
  end

  test "only the Training target ids are reported back" do
    training_target
    other_target

    assert_equal [training_target.id.to_s], Array(farmers_for[:target_mapping_ids])
  end

  test "a Training target covering both villages still offers both" do
    target("RPLC Extension", "Farmer's Training_Decent work",
      village_id: "11", village_name: "Kiding", farmer_ids: [@kiding_farmer.id])
    target("RPLC Extension", "Farmer's Training_Decent work",
      village_id: "22", village_name: "Durvata", farmer_ids: [@durvata_farmer.id])

    names = Array(farmers_for[:farmers]).map { |farmer| farmer[:farmer_name] }

    assert_includes names, "Kiding Farmer"
    assert_includes names, "Durvata Farmer",
      "both villages belong to Training targets here and must both be offered"
  end

  # An edit of a record saved against an Other target keeps that target, the
  # same exception the form's target list makes.
  test "an edit still reaches the village of the target it was saved against" do
    training_target
    record = ModuleRecord.create!(module_slug: "training-form", data: {
      "month" => MONTH, "target_mapping_id" => other_target.id.to_s
    })

    names = Array(farmers_for(exclude_record_id: record.id.to_s)[:farmers])
      .map { |farmer| farmer[:farmer_name] }

    assert_includes names, "Durvata Farmer",
      "the record's own village vanished while editing it"
  end

  # --- the save path: which farmers a training record may claim -------------

  def pending_names(data, exclude_record_id: nil)
    ids = api(exclude_record_id: exclude_record_id)
      .send(:pending_training_farmer_ids_for, data)
    Afl.where(id: Array(ids)).pluck(:farmer_name)
  end

  test "a save may not claim a farmer that belongs to an Other target" do
    # Both targets in one village, so only the Target Type can tell them apart.
    target("RPLC Extension", "Farmer's Training_Decent work",
      village_id: "11", village_name: "Kiding", farmer_ids: [@kiding_farmer.id])
    target("ICS-Doc", "ICS-Document collection",
      village_id: "11", village_name: "Kiding", farmer_ids: [@durvata_farmer.id])

    names = pending_names({
      "month" => MONTH, "gram_name" => "Kiding", "main_activity_type" => "Training",
      "main_activity" => ["RPLC Extension", "ICS-Doc"],
      "sub_activity" => ["Farmer's Training_Decent work", "ICS-Document collection"]
    })

    assert_includes names, "Kiding Farmer"
    assert_not_includes names, "Durvata Farmer",
      "the save path let a training record claim an Other target's farmer"
  end

  test "the save path still finds its own Training farmers" do
    training_target

    names = pending_names({
      "month" => MONTH, "gram_name" => "Kiding", "main_activity_type" => "Training",
      "main_activity" => "RPLC Extension",
      "sub_activity" => "Farmer's Training_Decent work"
    })

    assert_equal ["Kiding Farmer"], names
  end

  # An older save carries no main_activity_type at all, so comparing the type
  # the caller asked for cannot help. The Target Type of the target itself is
  # what keeps the Other target's farmer out.
  test "a save that names no Target Type still may not claim an Other farmer" do
    target("RPLC Extension", "Farmer's Training_Decent work",
      village_id: "11", village_name: "Kiding", farmer_ids: [@kiding_farmer.id])
    target("ICS-Doc", "ICS-Document collection",
      village_id: "11", village_name: "Kiding", farmer_ids: [@durvata_farmer.id])

    names = pending_names({
      "month" => MONTH, "gram_name" => "Kiding",
      "main_activity" => ["RPLC Extension", "ICS-Doc"],
      "sub_activity" => ["Farmer's Training_Decent work", "ICS-Document collection"]
    })

    assert_includes names, "Kiding Farmer"
    assert_not_includes names, "Durvata Farmer",
      "with no Target Type named, the Other target's farmer leaked in"
  end

  # The caller may also name the Target Type it is reporting against. A save
  # that asks for an Other type finds no training farmers, rather than being
  # handed the Training target's ones. This is the web's rule too.
  test "a save naming an Other Target Type claims no training farmers" do
    training_target

    names = pending_names({
      "month" => MONTH, "gram_name" => "Kiding", "main_activity_type" => "Other",
      "main_activity" => "RPLC Extension",
      "sub_activity" => "Farmer's Training_Decent work"
    })

    assert_empty names,
      "a save reporting an Other type was given the Training target's farmers"
  end

  # An activity nobody set up still counts as Training, as everywhere else.
  test "a farmer under an activity with no setup row is still claimable" do
    unlisted = farmer("Unlisted Farmer", village_id: "33", village_name: "Nowhere")
    target("Unlisted Activity", "Some Sub Activity",
      village_id: "33", village_name: "Nowhere", farmer_ids: [unlisted.id])

    names = pending_names({
      "month" => MONTH, "gram_name" => "Nowhere", "main_activity_type" => "Training",
      "main_activity" => "Unlisted Activity", "sub_activity" => "Some Sub Activity"
    })

    assert_includes names, "Unlisted Farmer"
  end
end
