require "test_helper"

class StaticFieldOptionsReuseTest < ActiveSupport::TestCase
  test "ordinary fields do not build unrelated financial years or dynamic lists" do
    controller = ModulesController.new
    controller.define_singleton_method(:financial_year_options) { raise "Unneeded financial year calculation" }
    controller.define_singleton_method(:vrp_name_options) { raise "Unneeded JJ read" }
    assert_equal ["High", "Medium", "Low"], controller.send(:static_field_options, "Priority")
    assert_equal ["Yes", "No"], controller.send(:static_field_options, "Can View")
    assert_equal [], controller.send(:static_field_options, "Ordinary text field")
    assert_equal Date::MONTHNAMES.compact, controller.send(:static_field_options, "Month Name")
  end

  test "dynamic fields retain their dedicated readers and static outputs remain mutable" do
    controller = ModulesController.new
    controller.define_singleton_method(:vrp_name_options) { ["Existing JJ"] }
    controller.define_singleton_method(:sidebar_submodule_names) { ["Existing module"] }
    assert_equal ["Existing JJ"], controller.send(:static_field_options, "VRP Name")
    assert_equal ["Existing module"], controller.send(:static_field_options, "Sub Module Name")
    travel_to Time.zone.local(2026, 12, 2) do
      assert_equal (2024..2031).map { |year| "#{year}-#{year + 1}" }, controller.send(:static_field_options, "Financial Year")
    end
    options = controller.send(:static_field_options, "Priority")
    options.first.replace("Changed")
    options.clear
    assert_equal ["High", "Medium", "Low"], controller.send(:static_field_options, "Priority")
  end
end
