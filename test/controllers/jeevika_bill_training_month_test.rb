require "test_helper"

class JeevikaBillTrainingMonthTest < ActiveSupport::TestCase
  test "bill counts the selected month even when training dates differ or are missing" do
    controller = ModulesController.new
    records = [
      { training_date: "2026-11-10", count: 95 },
      { training_date: "2026-12-01", count: 3 },
      { training_date: "", count: 1 }
    ]
    controller.define_singleton_method(:dashboard_training_form_records_for_month) { |_month| records }
    controller.define_singleton_method(:training_record_matches_dashboard_target?) { |_record, _target, _ids| true }
    controller.define_singleton_method(:training_summary) { |record| record }

    groups = controller.send(:jeevika_bill_training_records_by_date, [Object.new], "November", use_selected_month: true)
    assert_equal 99, groups.values.flatten.sum { |record| record[:count] }
    assert_equal 1, groups[nil].size

    invoice_groups = controller.send(:jeevika_bill_training_records_by_date, [Object.new], "November")
    assert_equal 95, invoice_groups.values.flatten.sum { |record| record[:count] }
  end
end
