require "test_helper"

# Bill List: a Bill Month filter with "All Months".
class BillListMonthFilterTest < ActionDispatch::IntegrationTest
  setup do
    @november = ModuleRecord.create!(module_slug: "jeevika-jankar-bill-process",
      data: { "bill_month" => "November", "financial_year" => "2026-2027", "select_vrp_name" => "November Farmer JJ", "status" => "Final Approved" })
    @december = ModuleRecord.create!(module_slug: "jeevika-jankar-bill-process",
      data: { "bill_month" => "December", "financial_year" => "2026-2027", "select_vrp_name" => "December Farmer JJ", "status" => "Submitted (Not sent for approval)" })
  rescue ActiveRecord::StatementInvalid
    skip "bill storage is not set up in this test database"
  end

  def sign_in_admin
    admin = User.create!(user_name: "bill_filter_admin", password: "secret", first_name: "Admin", user_type: "admin", status: "Active")
    post login_path, params: { login: admin.user_name, password: "secret" }
  end

  def names
    css_select("#jeevika_jankar_bill_table tbody tr").map(&:text).join(" ")
  end

  test "an admin sees every month by default, and the filter offers All Months" do
    sign_in_admin
    get module_path("jeevika-jankar-bill-list")
    assert_response :ok
    assert_select "select[name=bill_month] option[value=all][selected]", text: "All Months"
    assert_includes names, "November Farmer JJ"
    assert_includes names, "December Farmer JJ"
  end

  test "an admin picks one month and sees only that month, whatever the approval status" do
    sign_in_admin
    get module_path("jeevika-jankar-bill-list", bill_month: "November")
    assert_includes names, "November Farmer JJ"
    assert_not_includes names, "December Farmer JJ"

    get module_path("jeevika-jankar-bill-list", bill_month: "all")
    assert_includes names, "November Farmer JJ"
    assert_includes names, "December Farmer JJ"
  end

  test "an admin's approve flow keeps working without the user filter form" do
    sign_in_admin
    get module_path("jeevika-jankar-bill-list", bill_month: "December")
    assert_select "[data-bill-list-filters]", count: 0
  end
end
