require "test_helper"

# Monthly Worksheet: the Working Period is the day the Jeevika Jankar worked,
# one line per day, never the date the record was approved or the bill made.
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

  test "work per day counts a farmer once, on the first day they were covered" do
    records = [
      other(1, "completion_date" => "2026-11-07", "achievement" => "2", "selected_farmer_ids" => %w[a b]),
      other(2, "completion_date" => "2026-11-11", "achievement" => "2", "selected_farmer_ids" => %w[b c]),
      other(3, "completion_date" => "2026-11-11", "achievement" => "1", "selected_farmer_ids" => %w[d])
    ]
    work = calculator.send(:other_target_work_by_date, records)
    assert_equal({ Date.new(2026, 11, 7) => 2, Date.new(2026, 11, 11) => 2 }, work[:farmers])
    assert_equal({ Date.new(2026, 11, 7) => 2.0, Date.new(2026, 11, 11) => 3.0 }, work[:achievement])
  end

  test "an Other Target line is split into one line per working day" do
    c = calculator
    records = [
      other(1, "completion_date" => "2026-11-30", "achievement" => "30"),
      other(2, "completion_date" => "2026-11-12", "achievement" => "20")
    ].sort_by { |record| c.send(:other_target_work_date, record) }
    c.define_singleton_method(:approved_other_target_records_for_targets) { |_ids| records }
    item = { "main_activity_type" => "Other", "main_activity" => "ASA 360", "activity" => "Farmer Registration",
             "village" => "Baneya", "achievement_count" => "50", "target_mapping_id" => "9",
             "timesheet_dates" => "2026-12-14" }

    rows = c.send(:jeevika_bill_time_slot_rows_for_item, item)
    assert_equal [["12/11/2026", 20], ["30/11/2026", 30]], rows.map { |row| [row[:working_date], row[:number]] }
  end

  test "a training line with no dated farmers is split per training day, not all dates on one line" do
    c = calculator
    c.define_singleton_method(:jeevika_bill_training_records_for_invoice) { |*_args| {} }
    c.define_singleton_method(:bill_item_targets) { |_item| [] }
    c.define_singleton_method(:jeevika_bill_training_attendance_by_date) do |_item|
      { "2026-11-07" => %w[a b c], "2026-11-11" => %w[c d], "2026-11-30" => %w[e] }
    end
    bill = ModuleRecord.new(module_slug: "jeevika-jankar-bill-process", data: { "bill_month" => "November", "financial_year" => "2026-2027" })
    item = { "main_activity_type" => "Training", "main_activity" => "New Farmers Training", "activity" => "Concept Seeding",
             "village" => "Baneya", "achievement_count" => "5", "farmer_details" => [],
             "timesheet_dates" => "2026-11-07, 2026-11-11, 2026-11-30" }

    rows = c.send(:jeevika_bill_saved_worksheet_rows, bill, item)
    assert_equal [["07/11/2026", 3], ["11/11/2026", 1], ["30/11/2026", 1]], rows.map { |row| [row[:working_date], row[:number]] }
  end
end
