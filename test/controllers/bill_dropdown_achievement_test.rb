require "test_helper"

# A Jeevika Jankar only reaches the Bill Process dropdown once they have
# actually done something that month. A target of 80 with nothing completed is
# nothing to bill, so the name stays out; one completed farmer is enough to put
# it back.
#
# The browser reads two server-built lists and shows a Jeevika Jankar only when
# both agree:
#   jeevika_jankar_achievement_keys      "vrp_id|month" for anyone with work
#   jeevika_jankar_existing_bill_keys    who already holds that month
#
# This pins the first one. The second is pinned by jeevika_bill_duplicate_guard
# and one_bill_per_month.
class BillDropdownAchievementTest < ActiveSupport::TestCase
  MONTH = "November".freeze

  setup do
    @controller = ModulesController.new
    @controller.params = ActionController::Parameters.new({})
    @controller.define_singleton_method(:current_app_user) { { "user_type" => "admin" } }
    @controller.define_singleton_method(:admin_dashboard_user?) { true }
    @controller.define_singleton_method(:vrp_login_user?) { false }
    @controller.define_singleton_method(:module_mapped_vrp_scope_active?) { false }

    @vrp = Vrp.new(name: "MEENA SOREN", aadhar_no: "123456789012", account_no: "1",
      address: "A", branch: "B", date_of_birth: Date.new(1990, 1, 1),
      date_of_joining: Date.current, email: "meena_bill@example.test",
      experience_in_years: 0, father_husband_name: "F", gender: 1,
      ifsc_code: "TEST0123456", mobile_no: "9876543210",
      office_detail_id: 0, to_office_detail_id: 0)
    @vrp.save!(validate: false)

    @farmers = 2.times.map { |i| Afl.create!(farmer_name: "Farmer #{i}", fco_id: "f", fco: "FCO") }
  end

  # Target of 80 against which nothing has been reported yet.
  def assign_target(quantity: 80)
    TargetMapping.create!(vrp: @vrp, fco_id: "f", fco_name: "FCO",
      ics_id: "ics", village_id: "v", month_name: MONTH,
      main_activity_name: "Farmers' Training", activity_name: "Lead Farmers Meeting",
      target_quantity: quantity, afl_ids: @farmers.map(&:id))
  end

  # One farmer trained against that target.
  def report_work(target, farmers: [@farmers.first])
    ModuleEntry.create!(module_slug: "training-form", data: {
      "jeevika_jankar_id" => @vrp.id.to_s, "month" => MONTH,
      "main_activity" => "Farmers' Training", "main_activity_type" => "Training",
      "sub_activity" => "Lead Farmers Meeting", "target_mapping_id" => target.id.to_s,
      "selected_farmer_ids" => farmers.map { |f| f.id.to_s },
      "training_method" => "OPG Training", "training_date" => "2026-11-03"
    })
  end

  def offered?
    @controller.send(:jeevika_jankar_achievement_keys)
      .include?("#{@vrp.id}|#{MONTH.downcase}")
  end

  test "a target with nothing done keeps the name out of the dropdown" do
    assign_target(quantity: 80)

    assert_not offered?,
      "target 80, achievement 0 - there is nothing to bill, so the name must not appear"
  end

  test "one completed farmer is enough to bring the name back" do
    target = assign_target(quantity: 80)
    report_work(target)

    assert offered?,
      "80 ka target hai aur 1 bhi achievement hua - naam aana chahiye"
  end

  test "two completed farmers also qualify" do
    target = assign_target(quantity: 80)
    report_work(target, farmers: @farmers)

    assert offered?
  end

  test "a Jeevika Jankar with no target at all is not offered" do
    assert_not offered?
  end

  # --- the two rules together ------------------------------------------------
  #
  # This is the production failure end to end: the month must stay shut while a
  # returned bill is being corrected, even though the Jeevika Jankar has work
  # to show.

  def holds_month?(record)
    @controller.params = ActionController::Parameters.new({})
    @controller.send(:jeevika_jankar_bill_holds_month?, ModuleEntry.find(record.id))
  end

  def bill(status:)
    ModuleRecord.create!(module_slug: "jeevika-jankar-bill-process", data: {
      "select_vrp" => @vrp.id.to_s, "select_vrp_name" => @vrp.name,
      "bill_month" => MONTH, "financial_year" => "2026-2027",
      "status" => status, "record_state" => "Active", "grand_total" => "5000"
    })
  end

  test "a returned bill keeps the month shut even though there is work to bill" do
    target = assign_target(quantity: 80)
    report_work(target)
    returned = bill(status: "Returned by Prabhajot Singh (PD-Finance)")

    assert offered?, "the work is there, so the achievement rule alone would allow it"
    assert holds_month?(returned),
      "this is the bug that made four Jeevika Jankars get two November bills"
  end

  test "a rejected bill opens the month again when there is work to bill" do
    target = assign_target(quantity: 80)
    report_work(target)
    rejected = bill(status: "Rejected by Anurag Patel (PMC-Oprection)")

    assert offered?
    assert_not holds_month?(rejected),
      "a rejection ends that bill - the month is billed again as a new one"
  end

  test "no work means no bill even after a rejection frees the month" do
    assign_target(quantity: 80)
    rejected = bill(status: "Rejected by Anurag Patel (PMC-Oprection)")

    assert_not holds_month?(rejected), "the month is free"
    assert_not offered?, "but there is still nothing to bill, so the name stays out"
  end

  # Work reported for another month must not unlock this one.
  test "work in another month does not qualify" do
    target = TargetMapping.create!(vrp: @vrp, fco_id: "f", fco_name: "FCO",
      ics_id: "ics", village_id: "v", month_name: "October",
      main_activity_name: "Farmers' Training", activity_name: "Lead Farmers Meeting",
      target_quantity: 80, afl_ids: @farmers.map(&:id))
    ModuleEntry.create!(module_slug: "training-form", data: {
      "jeevika_jankar_id" => @vrp.id.to_s, "month" => "October",
      "main_activity" => "Farmers' Training", "main_activity_type" => "Training",
      "sub_activity" => "Lead Farmers Meeting", "target_mapping_id" => target.id.to_s,
      "selected_farmer_ids" => [@farmers.first.id.to_s],
      "training_method" => "OPG Training", "training_date" => "2026-10-03"
    })

    assert_not offered?, "October ka kaam November ka bill nahi kholta"
    assert_includes @controller.send(:jeevika_jankar_achievement_keys),
      "#{@vrp.id}|october"
  end
end
