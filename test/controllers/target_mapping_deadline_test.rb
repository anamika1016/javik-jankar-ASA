require "test_helper"

class TargetMappingDeadlineTest < Minitest::Test
  def controller_for(month, completion_date: nil, edit_month: nil)
    controller = TargetMappingsController.new
    controller.params = ActionController::Parameters.new(target_mapping: { month_name: month, completion_date: completion_date }.compact)
    saved = edit_month && Struct.new(:month_name).new(edit_month)
    controller.define_singleton_method(:editable_target) { saved }
    controller
  end

  def with_deadline_day(day)
    original = TargetMappingDeadline.method(:day)
    TargetMappingDeadline.define_singleton_method(:day) { day }
    yield
  ensure
    TargetMappingDeadline.define_singleton_method(:day, original)
  end

  def test_month_closes_after_its_deadline_day
    with_deadline_day(7) do
      assert_nil TargetMappingDeadline.error_message("January", today: Date.new(2027, 1, 7))
      assert_match "Target submission is closed", TargetMappingDeadline.error_message("January", today: Date.new(2027, 1, 8))
    end
  end

  def test_future_months_stay_open_and_past_months_are_closed
    with_deadline_day(7) do
      today = Date.new(2027, 1, 2)
      assert_nil TargetMappingDeadline.error_message("February", today: today)
      assert_nil TargetMappingDeadline.error_message("January", today: today)
      assert_match "December 2026", TargetMappingDeadline.error_message("December", today: today)
    end
  end

  def test_completion_date_sets_the_year
    with_deadline_day(7) do
      today = Date.new(2027, 1, 20)
      assert_equal Date.new(2027, 7, 7), TargetMappingDeadline.last_date("July", completion_date: Date.new(2027, 7, 15), today: today)
      assert_nil TargetMappingDeadline.error_message("July", completion_date: Date.new(2027, 7, 15), today: today)
    end
  end

  def test_saved_day_is_used_and_bad_values_fall_back_to_seven
    original = AppSetting.method(:value_for)
    { "3" => 3, "29" => 7, "abc" => 7, nil => 7 }.each do |stored, expected|
      AppSetting.define_singleton_method(:value_for) { |_key| stored }
      assert_equal expected, TargetMappingDeadline.day
    end
  ensure
    AppSetting.define_singleton_method(:value_for, original)
  end

  def test_create_refuses_a_closed_month
    with_deadline_day(1) do
      closed_month = Date::MONTHNAMES[Date.current.prev_month.month]
      assert_match "Target submission is closed", controller_for(closed_month).send(:target_deadline_error)
      assert_nil controller_for("").send(:target_deadline_error)
    end
  end

  def test_saved_target_kept_on_its_month_can_still_be_edited
    with_deadline_day(1) do
      closed_month = Date::MONTHNAMES[Date.current.prev_month.month]
      assert_nil controller_for(closed_month, edit_month: closed_month).send(:target_deadline_error)
      other_closed = Date::MONTHNAMES[Date.current.prev_month.prev_month.month]
      refute_nil controller_for(other_closed, edit_month: closed_month).send(:target_deadline_error)
    end
  end
end
