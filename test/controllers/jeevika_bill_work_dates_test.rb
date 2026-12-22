require "test_helper"

# Monthly Worksheet: a line's Working Period is the day the Jeevika Jankar
# completed the work, never the date the record was approved or the bill made,
# and its Achievement is the figure the bill was made for.
class JeevikaBillWorkDatesTest < ActiveSupport::TestCase
  def calculator
    ModulesController.new.tap { |c| c.define_singleton_method(:model_ready?) { |_| true } }
  end

  def with_farmer(id, data)
    other(id, data).tap { |record| record.module_slug = "other-target-with-farmer" }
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

  test "the invoice has a line for every day the Jeevika Jankar worked in the bill month" do
    c = calculator
    seeding = [
      other(1, "completion_date" => "2026-10-30", "achievement" => "17"), # October: another bill
      other(2, "completion_date" => "2026-11-07", "achievement" => "15"),
      other(3, "completion_date" => "2026-11-11", "achievement" => "22"),
      other(4, "completion_date" => "2026-11-30", "achievement" => "14"),
      other(5, "completion_date" => "2026-11-15", "achievement" => "40"),
      other(6, "completion_date" => "2026-11-15", "achievement" => "8")   # same day, added
    ]
    # The same work saved again on Other Target with Farmer, plus a day only there.
    seeding += [
      with_farmer(8, "completion_date" => "2026-11-07", "achievement" => "15"),
      with_farmer(9, "completion_date" => "2026-11-12", "achievement" => "37")
    ]
    registration = [other(7, "completion_date" => "2026-11-30", "achievement" => "50"),
                    with_farmer(10, "completion_date" => "2026-11-30", "achievement" => "50")]
    # Saved only on Other Target with Farmer: that list is used.
    visits = [with_farmer(11, "completion_date" => "2026-11-05", "achievement" => "6")]
    by_target = { "11" => seeding, "12" => registration, "13" => visits }
    c.define_singleton_method(:approved_other_target_records_for_targets) do |ids|
      ids.compact.flat_map { |id| by_target.fetch(id.to_s, []) }.sort_by { |r| [other_target_work_date(r), r.id] }
    end
    c.define_singleton_method(:jeevika_bill_training_records_for_invoice) { |*_args| {} }
    c.define_singleton_method(:bill_item_targets) { |_item| [] }
    c.define_singleton_method(:jeevika_bill_training_attendance_by_date) { |_item| {} }
    bill = ModuleRecord.new(module_slug: "jeevika-jankar-bill-process", data: {
      "bill_month" => "November", "financial_year" => "2026-2027",
      "bill_items" => [
        { "main_activity_type" => "Other", "main_activity" => "ASA 360", "activity" => "Farmer Registration", "achievement_count" => "50", "target_mapping_id" => "12" },
        { "main_activity_type" => "Training", "main_activity" => "New Farmers Training", "activity" => "Concept Seeding", "achievement_count" => "140", "target_mapping_ids" => ["11"] },
        { "main_activity_type" => "Other with Farmer", "main_activity" => "Farmer House Visit", "activity" => "Visit", "achievement_count" => "6", "target_mapping_id" => "13" },
        # No Other Target entries: shown as before, one line.
        { "main_activity_type" => "Training", "main_activity" => "Farmers Training", "activity" => "Organic", "achievement_count" => "9",
          "farmer_details" => [], "timesheet_dates" => "2026-11-20" }
      ]
    })

    rows = c.send(:jeevika_bill_time_slot_rows, bill).map { |row| [row[:activity], row[:working_date], row[:number]] }
    assert_equal [
      ["Farmer Registration", "30/11/2026", 50],
      ["Concept Seeding", "07/11/2026", 15],
      ["Concept Seeding", "11/11/2026", 22],
      ["Concept Seeding", "15/11/2026", 48],
      ["Concept Seeding", "30/11/2026", 14],
      ["Visit", "05/11/2026", 6],
      ["Organic", "20/11/2026", 9]
    ], rows
  end

  test "bill details Working Period lists the item's worked days from the worksheet" do
    c = calculator
    records = [
      other(1, "completion_date" => "2026-11-12", "achievement" => "4"),
      other(2, "completion_date" => "2026-11-30", "achievement" => "6"),
      other(3, "completion_date" => "2026-11-12", "achievement" => "2")
    ]
    c.define_singleton_method(:approved_other_target_records_for_targets) { |_ids| records }
    bill = ModuleRecord.new(module_slug: "jeevika-jankar-bill-process", data: { "bill_month" => "November", "financial_year" => "2026-2027" })
    item = { "main_activity_type" => "Other", "main_activity" => "ASA 360", "activity" => "Farmer Registration",
             "village" => "Baneya", "achievement_count" => "12", "target_mapping_id" => "9" }

    assert_equal "12/11/2026, 30/11/2026", c.send(:jeevika_bill_item_working_period, bill, item)
  end

  test "bill details Working Period is a dash when no work day is known" do
    c = calculator
    c.define_singleton_method(:approved_other_target_records_for_targets) { |_ids| [] }
    bill = ModuleRecord.new(module_slug: "jeevika-jankar-bill-process", data: {})
    item = { "main_activity_type" => "Other", "achievement_count" => "3", "target_mapping_id" => "9" }

    assert_equal "-", c.send(:jeevika_bill_item_working_period, bill, item)
  end

  test "a training line's Working Period is that session's own date, not every date of the target" do
    c = calculator
    c.define_singleton_method(:approved_other_target_records_for_targets) { |_ids| [] }
    bill = ModuleRecord.new(module_slug: "jeevika-jankar-bill-process", data: { "bill_month" => "October", "financial_year" => "2026-2027" })
    first = { "main_activity_type" => "Training", "target_mapping_id" => "9", "timesheet_dates" => "2026-10-01" }
    second = { "main_activity_type" => "Training", "target_mapping_id" => "9", "timesheet_dates" => "",
               "farmer_details" => [{ "training_date" => "2026-10-04", "status" => "Completed" },
                                    { "training_date" => "2026-10-09", "status" => "Pending" }] }

    assert_equal "01/10/2026", c.send(:jeevika_bill_item_working_period, bill, first)
    assert_equal "04/10/2026", c.send(:jeevika_bill_item_working_period, bill, second)
  end

  test "the bill's Working Period box lists every worksheet day once, in date order" do
    c = calculator
    c.define_singleton_method(:jeevika_bill_time_slot_rows) do |_record|
      [{ working_date: "10/10/2026" }, { working_date: "01/10/2026" }, { working_date: "10/10/2026" }, { working_date: "-" }]
    end

    assert_equal "01/10/2026, 10/10/2026", c.send(:jeevika_bill_working_period, ModuleRecord.new(data: {}))
  end

  test "the bill list Working Period uses each line's own date and preloaded Other Target days" do
    c = calculator
    bill = ModuleRecord.new(module_slug: "jeevika-jankar-bill-process", data: {
      "bill_month" => "October", "financial_year" => "2026-2027",
      "bill_items" => [
        { "main_activity_type" => "Training", "target_mapping_id" => "1", "timesheet_dates" => "2026-10-04" },
        { "main_activity_type" => "Other", "target_mapping_id" => "2", "timesheet_dates" => "2026-11-20" }
      ]
    })
    preloaded = { "2" => [other(5, "completion_date" => "2026-10-30", "achievement" => "3"),
                          other(6, "completion_date" => "2026-11-02", "achievement" => "1")] }

    assert_equal "04/10/2026, 30/10/2026", c.send(:jeevika_bill_list_working_period, bill, preloaded)
  end
end
