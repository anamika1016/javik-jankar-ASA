require "test_helper"

# A Jeevika Jankar login can only view bills: edit, delete, send for approval
# and Active/Inactive are refused, whatever menus Access Control gives it.
class JeevikaJankarBillViewOnlyTest < ActionController::TestCase
  tests ModulesController

  setup do
    vrp = Vrp.new(name: "View Only JJ", aadhar_no: "123456789013", account_no: "123", address: "A",
      branch: "B", date_of_birth: Date.new(1990, 1, 1), date_of_joining: Date.current, gender: 1,
      ifsc_code: "TEST0123456", mobile_no: "9000000077", office_detail_id: 0, to_office_detail_id: 0,
      experience_in_years: 0, father_husband_name: "Father", email: "view-only-jj@example.test")
    vrp.save!(validate: false)
    viewer = { "id" => vrp.id, "record_type" => "Vrp", "user_type" => "vrp", "username" => "9000000077", "name" => "View Only JJ" }
    @controller.define_singleton_method(:current_app_user) { viewer }
    @bill = ModuleRecord.create!(module_slug: "jeevika-jankar-bill-process", data: {
      "select_vrp" => vrp.id.to_s, "bill_month" => "December", "financial_year" => "2026-2027",
      "status" => "Submitted (Not sent for approval)", "record_state" => "Active"
    })
  end

  def assert_refused
    assert_redirected_to module_path("jeevika-jankar-bill-list")
    assert_equal "Jeevika Jankar login can only view bills.", flash[:alert]
    assert_equal "Submitted (Not sent for approval)", @bill.reload.data["status"]
    assert_equal "Active", @bill.data["record_state"]
  end

  test "a Jeevika Jankar cannot change their bill's state" do
    patch :set_bill_state, params: { module_slug: "jeevika-jankar-bill-list", id: @bill.id, state: "Inactive" }
    assert_refused
  end

  test "a Jeevika Jankar cannot send their bill for approval" do
    patch :send_bill_for_approval, params: { module_slug: "jeevika-jankar-bill-list", id: @bill.id }
    assert_refused
  end

  test "a Jeevika Jankar cannot open, update or delete their bill" do
    get :edit, params: { module_slug: "jeevika-jankar-bill-process", id: @bill.id }
    assert_refused
    patch :update, params: { module_slug: "jeevika-jankar-bill-process", id: @bill.id, module_record: { remarks: "changed" } }
    assert_refused
    delete :destroy, params: { module_slug: "jeevika-jankar-bill-list", id: @bill.id }
    assert_refused
    assert ModuleEntry.exists?(@bill.id)
  end

  test "the Bill List toolbar shows a Jeevika Jankar only Export" do
    get :show, params: { slug: "jeevika-jankar-bill-list" }
    assert_response :success
    assert_select "[data-bill-send-selected]", 0
    assert_select "[data-module-edit-selected]", 0
    assert_select "[data-bill-state-selected]", 0
    assert_select "[data-bill-delete-selected]", 0
    assert_select ".vrp-list-toolbar [data-export-table]", 1
  end
end
