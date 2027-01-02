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

  def test_month_own_date_reopens_a_past_month
    with_deadline_day(7) do
      today = Date.new(2027, 1, 2)
      dates = { "2026-12" => "2027-01-10" }
      assert_equal Date.new(2027, 1, 10), TargetMappingDeadline.last_date("December", today: today, dates: dates)
      assert_equal Date.new(2026, 11, 7), TargetMappingDeadline.last_date("November", today: today, dates: dates)
    end
  end

  def test_error_message_names_the_target_month_not_the_last_date_month
    original = TargetMappingDeadline.method(:month_dates)
    TargetMappingDeadline.define_singleton_method(:month_dates) { { "2026-12" => "2027-01-10" } }
    with_deadline_day(7) do
      assert_nil TargetMappingDeadline.error_message("December", today: Date.new(2027, 1, 10))
      message = TargetMappingDeadline.error_message("December", today: Date.new(2027, 1, 11))
      assert_match "targets for December 2026 was 10 January 2027", message
    end
  ensure
    TargetMappingDeadline.define_singleton_method(:month_dates, original)
  end

  def test_month_key_follows_the_april_financial_year
    assert_equal "2026-12", TargetMappingDeadline.month_key("2026-2027", "December")
    assert_equal "2027-01", TargetMappingDeadline.month_key("2026-2027", "January")
    assert_equal "2026-04", TargetMappingDeadline.month_key("2026-2027", "April")
    assert_nil TargetMappingDeadline.month_key("", "January")
    assert_nil TargetMappingDeadline.month_key("2026-2027", "")
    assert_equal %w[2025-2026 2026-2027 2027-2028], TargetMappingDeadline.financial_year_options(Date.new(2027, 1, 2))
  end

  def test_bad_saved_month_dates_are_ignored
    original = AppSetting.method(:value_for)
    AppSetting.define_singleton_method(:value_for) { |_key| '{"2026-12":"2027-01-10","bad":"x","2026-11":"nope"}' }
    assert_equal({ "2026-12" => "2027-01-10" }, TargetMappingDeadline.month_dates)
    AppSetting.define_singleton_method(:value_for) { |_key| "not json" }
    assert_equal({}, TargetMappingDeadline.month_dates)
  ensure
    AppSetting.define_singleton_method(:value_for, original)
  end
end
