require "test_helper"

class VrpDashboardGroupedOtherTargetTest < ActiveSupport::TestCase
  test "extra achievement cannot cancel another target's pending work" do
    rows = [
      { target: 20, completed: 20, full_training_achievement: 27 },
      { target: 20, completed: 7, full_training_achievement: 7 }
    ]

    assert_equal({ assigned: 40.0, achieved: 34.0, pending: 13.0 },
      ModulesController.new.send(:vrp_dashboard_target_totals, rows))
  end

  test "totals use completed quantity for legacy rows without full achievement" do
    assert_equal({ assigned: 20.0, achieved: 7.0, pending: 13.0 },
      ModulesController.new.send(:vrp_dashboard_target_totals, [{ target: 20, completed: 7 }]))
  end

  test "grouped other target cards and progress count achievement once" do
    controller = ModulesController.new
    targets = [101, 102].map do |id|
      TargetMapping.new(id: id, month_name: "November", target_quantity: 20,
        main_activity_name: "ASA 360", activity_name: "Farmer Registration",
        completion_date: Date.new(2026, 11, 30), afl_ids: [])
    end
    controller.define_singleton_method(:jeevika_jankar_main_activity_settings) { {} }
    controller.define_singleton_method(:jeevika_jankar_sub_activity_settings) { |_| {} }
    controller.define_singleton_method(:jeevika_jankar_activity_setting_for) { |*| { main_activity_type: "Other" } }
    controller.define_singleton_method(:approved_other_target_achievement_index) do
      { "101" => { achievement: 7 }, "102" => { achievement: 7 } }
    end
    controller.define_singleton_method(:dashboard_target_mapping_group_key_counts) { |_| {} }
    controller.define_singleton_method(:dashboard_target_batch_keys) { |_| { 101 => "batch", 102 => "batch" } }
    controller.define_singleton_method(:target_farmer_ids) { |_| [] }
    controller.define_singleton_method(:vrp_dashboard_completed_farmer_ids_for_target) { |_| [] }
    controller.define_singleton_method(:training_weekly_achievement_farmer_ids) { |*| [[], [], [], []] }

    rows = controller.send(:vrp_dashboard_target_progress_rows, targets, [])

    assert_equal 1, rows.size
    assert_equal 7, rows.first[:completed]
    assert_equal 13, rows.first[:pending]
    assert_equal({ assigned: 20.0, achieved: 7.0, pending: 13.0 },
      controller.send(:vrp_dashboard_target_totals, rows))

    # A legacy bill can supply completion even without an Other Target entry.
    controller.define_singleton_method(:approved_other_target_achievement_index) { {} }
    controller.define_singleton_method(:vrp_target_completed_quantity) { |*, **| 7.0 }
    bill_rows = controller.send(:vrp_dashboard_target_progress_rows, targets, [])
    assert_equal({ assigned: 20.0, achieved: 7.0, pending: 13.0 },
      controller.send(:vrp_dashboard_target_totals, bill_rows))
  end
end
