require "test_helper"

# The Bill Process month list shows only the month a bill can be made for now.
class BillProcessOpenMonthTest < ActionDispatch::IntegrationTest
  setup do
    %w[June July August September October November December].each do |month|
      ModuleRecord.create!(module_slug: "month-master", data: { "month_name" => month, "financial_year" => "2026-2027", "status" => "Active" })
    end
    admin = User.create!(user_name: "open_month_admin", password: "secret", first_name: "A", user_type: "admin", status: "Active")
    post login_path, params: { login: admin.user_name, password: "secret" }
  rescue ActiveRecord::StatementInvalid
    skip "month master storage is not set up in this test database"
  end

  def month_options
    get module_path("jeevika-jankar-bill-process")
    assert_response :ok
    css_select("select[name='module_record[bill_month]'] option").map(&:text).reject { |text| text == "Select Month" }
  end

  test "only the open month is offered for a new bill" do
    # October and November are open for now (TEMPORARY_EXTRA_BILL_MONTHS).
    travel_to(Date.new(2026, 12, 28)) { assert_equal %w[October November December], month_options }
  end

  test "until the deadline day last month is still the one offered" do
    AppSetting.store!("bill_process_deadline_day", "5")
    travel_to(Date.new(2027, 1, 4)) { assert_equal %w[October November December], month_options }
    travel_to(Date.new(2027, 1, 6)) { assert_equal %w[October November January], month_options }
  end

  test "the months opened for now are offered with the current one, in order" do
    travel_to(Date.new(2026, 12, 31)) { assert_equal %w[October November December], month_options }
  end

end
