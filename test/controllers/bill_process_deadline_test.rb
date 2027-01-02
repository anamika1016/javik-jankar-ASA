require "test_helper"

# A month's Jeevika Jankar bill can be made until the Bill Process Deadline day
# of the next month (3 by default): December's bill until 3 January.
class BillProcessDeadlineTest < ActiveSupport::TestCase
  setup do
    @controller = ModulesController.new
    @controller.define_singleton_method(:model_ready?) { |_| true }
    @controller.define_singleton_method(:record_source_slug) { "jeevika-jankar-bill-process" }
  end

  def errors_on(today, data)
    travel_to(today) { @controller.send(:jeevika_bill_deadline_error_messages, data) }
  end

  def december
    { "bill_month" => "December", "financial_year" => "2026-2027", "select_vrp" => "93" }
  end

  test "December's bill is allowed until 3 January and refused from 4 January" do
    assert_empty errors_on(Date.new(2026, 12, 23), december)
    assert_empty errors_on(Date.new(2027, 1, 3), december)
    assert_equal ["December 2026 ka bill 03/01/2027 tak hi ban sakta tha. Ab ye bill nahi ban sakta."],
      errors_on(Date.new(2027, 1, 4), december)
  end

  test "January to March belong to the second year of the financial year" do
    march = december.merge("bill_month" => "March")
    assert_empty errors_on(Date.new(2027, 4, 3), march)
    refute_empty errors_on(Date.new(2027, 4, 4), march)
  end

  test "the day saved on the Bill Process Deadline page is used" do
    AppSetting.store!("bill_process_deadline_day", "10")
    assert_empty errors_on(Date.new(2027, 1, 10), december)
    refute_empty errors_on(Date.new(2027, 1, 11), december)
  end

  test "an unusable saved day falls back to 3" do
    AppSetting.store!("bill_process_deadline_day", "40")
    assert_equal 3, @controller.send(:bill_process_deadline_day)
  end

  test "a re-bill after a returned bill is not held to the deadline" do
    ModuleRecord.create!(module_slug: "jeevika-jankar-bill-process",
                         data: december.merge("status" => "Returned by First Approver"))
    assert_empty errors_on(Date.new(2027, 1, 20), december)
    refute_empty errors_on(Date.new(2027, 1, 20), december.merge("select_vrp" => "94"))
    assert_includes @controller.send(:jeevika_bill_rebill_months), "december|2026-2027"
  end

  test "editing a saved bill is not held to the deadline" do
    @controller.instance_variable_set(:@record, ModuleRecord.new(data: december))
    @controller.define_singleton_method(:jeevika_jankar_bill_error_messages) { |_data| [] }
    travel_to(Date.new(2027, 2, 1)) do
      assert_empty @controller.send(:module_data_error_messages, december)
    end
  end

  test "the master accepts a day from 1 to 28 only" do
    @controller.define_singleton_method(:record_source_slug) { "bill-process-deadline" }
    assert_empty @controller.send(:module_data_error_messages, { "deadline_day" => "3" })
    assert_equal ["Deadline Day 1 se 28 ke beech hona chahiye."], @controller.send(:module_data_error_messages, { "deadline_day" => "31" })
    assert_equal ["Deadline Day required hai."], @controller.send(:module_data_error_messages, { "deadline_day" => "" })
  end

  test "the open month is last month until the deadline day, then this month" do
    AppSetting.store!("bill_process_deadline_day", "5")
    assert_equal Date.new(2026, 12, 1), @controller.send(:jeevika_bill_open_month, Date.new(2027, 1, 5))
    assert_equal Date.new(2027, 1, 1), @controller.send(:jeevika_bill_open_month, Date.new(2027, 1, 6))
    assert_equal Date.new(2026, 12, 1), @controller.send(:jeevika_bill_open_month, Date.new(2026, 12, 28))
  end

  test "a new bill for a month that is not open yet is refused" do
    january = december.merge("bill_month" => "January")
    assert_equal ["Abhi January 2027 ka bill nahi ban sakta. Abhi December 2026 ka bill banayein."],
      errors_on(Date.new(2026, 12, 28), january)
    assert_empty errors_on(Date.new(2027, 1, 10), january)
  end

  test "a month opened for now (TEMPORARY_EXTRA_BILL_MONTHS) can be billed after its deadline" do
    november = december.merge("bill_month" => "November")
    refute_empty errors_on(Date.new(2026, 12, 31), november)
    @controller.define_singleton_method(:bill_process_extra_months) { [Date.new(2026, 11, 1)] }
    assert_empty errors_on(Date.new(2026, 12, 31), november)
  end

  test "a month given its own last date on the deadline page can be billed until that date" do
    november = december.merge("bill_month" => "November")
    AppSetting.store!("bill_process_month_deadlines", { "2026-11" => "2027-01-10" }.to_json)
    assert_empty errors_on(Date.new(2027, 1, 10), november)
    @controller.remove_instance_variable(:@bill_process_extra_months)
    assert_equal ["November 2026 ka bill 10/01/2027 tak hi ban sakta tha. Ab ye bill nahi ban sakta."],
      errors_on(Date.new(2027, 1, 11), november)
  end

  test "the month-wise list adds open months to the Bill Process dropdown" do
    AppSetting.store!("bill_process_month_deadlines", { "2026-11" => "2027-01-10", "2026-10" => "2027-01-01" }.to_json)
    months = travel_to(Date.new(2027, 1, 5)) { @controller.send(:jeevika_bill_allowed_months) }
    assert_equal [Date.new(2026, 11, 1), Date.new(2027, 1, 1)], months
  end
end
