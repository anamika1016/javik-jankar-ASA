require "test_helper"

class JeevikaBillAchievementGuardTest < ActiveSupport::TestCase
  setup do
    @controller = ModulesController.new
    @data = { "select_vrp" => "165", "bill_month" => "November", "grand_total" => "5000" }
  end

  def achievement_errors(rows)
    @controller.define_singleton_method(:jeevika_jankar_bill_rows) do |vrp_id:, month_name:|
      raise "wrong JJ/month" unless vrp_id == "165" && month_name == "November"
      rows
    end
    @controller.send(:jeevika_jankar_bill_error_messages, @data)
      .grep(/kam se kam 1 farmer/)
  end

  test "fully pending targets and missing targets cannot be billed" do
    assert_equal 1, achievement_errors([{ target_quantity: 150, achievement_count: 0 }]).size
    assert_equal 1, achievement_errors([]).size
  end

  test "one completed farmer or activity is enough even with other pending targets" do
    assert_empty achievement_errors([
      { target_quantity: 150, achievement_count: 0 },
      { target_quantity: 150, achievement_count: 1 }
    ])
  end
end
