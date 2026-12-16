require "test_helper"

# Monthly Worksheet: a line's Working Period is the day the Jeevika Jankar
# completed the work, never the date the record was approved or the bill made,
# and its Achievement is the figure the bill was made for.
class JeevikaBillWorkDatesTest < ActiveSupport::TestCase
  def calculator
    ModulesController.new.tap { |c| c.define_singleton_method(:model_ready?) { |_| true } }
  end

  # Last edited on 14/12/2026, the day the bill was being prepared.
  def other(id, data = {}, **fields)
    data = data.merge(fields.transform_keys(&:to_s))
    ModuleRecord.new(id: id, module_slug: "other-target", updated_at: Time.utc(2026, 12, 14), data: { "status" => "Active" }.merge(data))
  end

  test "the work date is the Completion Date, not the day the record was approved" do
    c = calculator
    assert_equal Date.new(2026, 11, 7), c.send(:other_target_work_date, other(1, "completion_date" => "2026-11-07"))
    assert_equal Date.new(2026, 11, 9), c.send(:other_target_work_date, other(2, "date" => "2026-11-09"))
    assert_equal Date.new(2026, 11, 5), c.send(:other_target_work_date, other(3, "achievement_date" => "2026-11-05", "completion_date" => "2026-11-07"))
    assert_equal Date.new(2026, 12, 14), c.send(:other_target_work_date, other(4, {}))
  end

  test "an Other Target activity is one line: the billed achievement on the day the work was completed" do
    c = calculator
    # The records now add up to more than was billed (work saved after the bill).
    records = [
      other(1, "completion_date" => "2026-11-12", "achievement" => "40"),
      other(2, "completion_date" => "2026-11-30", "achievement" => "60")
    ]
    c.define_singleton_method(:approved_other_target_records_for_targets) { |_ids| records }
    item = { "main_activity_type" => "Other", "main_activity" => "ASA 360", "activity" => "Farmer Registration",
             "village" => "Baneya", "achievement_count" => "50", "target_mapping_id" => "9",
             "timesheet_dates" => "2026-12-14" }

    rows = c.send(:jeevika_bill_time_slot_rows_for_item, item)
    assert_equal [["30/11/2026", 50]], rows.map { |row| [row[:working_date], row[:number]] }
  end

  test "a training activity without dated farmers is one line on its last training day, not every date" do
    c = calculator
    c.define_singleton_method(:jeevika_bill_training_records_for_invoice) { |*_args| {} }
    c.define_singleton_method(:bill_item_targets) { |_item| [] }
    c.define_singleton_method(:jeevika_bill_training_attendance_by_date) do |_item|
      { "2026-11-07" => %w[a b c], "2026-11-11" => %w[c d], "2026-11-30" => %w[e] }
    end
    bill = ModuleRecord.new(module_slug: "jeevika-jankar-bill-process", data: { "bill_month" => "November", "financial_year" => "2026-2027" })
    item = { "main_activity_type" => "Training", "main_activity" => "New Farmers Training", "activity" => "Concept Seeding",
             "village" => "Baneya", "achievement_count" => "140", "farmer_details" => [],
             "timesheet_dates" => "2026-11-07, 2026-11-11, 2026-12-02" }

    rows = c.send(:jeevika_bill_saved_worksheet_rows, bill, item)
    assert_equal [["30/11/2026", 140]], rows.map { |row| [row[:working_date], row[:number]] }
  end

  test "a bill with two activities shows two lines" do
    c = calculator
    c.define_singleton_method(:jeevika_bill_training_records_for_invoice) { |*_args| {} }
    c.define_singleton_method(:bill_item_targets) { |_item| [] }
    # Like the real one: attendance exists only for training activities.
    c.define_singleton_method(:jeevika_bill_training_attendance_by_date) do |item|
      item["main_activity_type"] == "Training" ? { "2026-11-07" => %w[a], "2026-11-30" => %w[b] } : {}
    end
    registration = [other(1, "completion_date" => "2026-11-30", "achievement" => "100")]
    c.define_singleton_method(:approved_other_target_records_for_targets) { |_ids| registration }
    bill = ModuleRecord.new(module_slug: "jeevika-jankar-bill-process", data: {
      "bill_month" => "November", "financial_year" => "2026-2027",
      "bill_items" => [
        { "main_activity_type" => "Other", "main_activity" => "ASA 360", "activity" => "Farmer Registration", "achievement_count" => "50", "target_mapping_id" => "9" },
        { "main_activity_type" => "Training", "main_activity" => "New Farmers Training", "activity" => "Concept Seeding", "achievement_count" => "140", "farmer_details" => [] }
      ]
    })

    rows = c.send(:jeevika_bill_time_slot_rows, bill)
    assert_equal [["ASA 360", "30/11/2026", 50], ["New Farmers Training", "30/11/2026", 140]],
      rows.map { |row| [row[:tci], row[:working_date], row[:number]] }
  end
end
