require "test_helper"

# A month's Jeevika Jankar bill can be made until the Bill Process Deadline day
# of the next month (3 by default): December's bill until 3 January.
class BillProcessDeadlineTest < ActiveSupport::TestCase
  setup do
    @controller = ModulesController.new
    @controller.define_singleton_method(:model_ready?) { |_| true }
    @controller.define_singleton_method(:record_source_slug) { "jeevika-jankar-bill-process" }
  end

  # Newest first, as the master is read.
  def deadlines(*entries)
    records = entries.map { |day, status| ModuleRecord.new(data: { "deadline_day" => day.to_s, "status" => status }) }
    @controller.define_singleton_method(:bill_process_deadline_entries) { records }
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

  test "the latest active master entry sets the day" do
    deadlines([5, "Inactive"], [10, "Active"], [20, "Active"])
    assert_empty errors_on(Date.new(2027, 1, 10), december)
    refute_empty errors_on(Date.new(2027, 1, 11), december)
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
end
