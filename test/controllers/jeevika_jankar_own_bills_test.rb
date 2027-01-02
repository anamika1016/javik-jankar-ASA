require "test_helper"

# A Jeevika Jankar login sees only their own bills, whatever menus (Bill List,
# Payment List ...) Access Control gives them.
class JeevikaJankarOwnBillsTest < ActiveSupport::TestCase
  def create_vrp(name, mobile)
    Vrp.create!(
      name: name, father_husband_name: "Father", gender: :male, date_of_birth: Date.new(1990, 1, 1),
      date_of_joining: Date.current, aadhar_no: "1234567#{mobile.last(5)}", account_no: "1234567890",
      bank_name: "Test Bank", branch: "Branch", ifsc_code: "TEST0123456", address: "Address",
      mobile_no: mobile, email: "own-bills-#{SecureRandom.hex(4)}@example.com", experience_in_years: 1,
      office_detail_id: 0, to_office_detail_id: 0, vrp_type_ids: [1], gram_panchayat_ids: [1],
      village_ids: [1], is_active: true, status: 55, is_deleted: false
    )
  end

  def bill_for(vrp, extra = {})
    ModuleRecord.create!(module_slug: "jeevika-jankar-bill-process", data: {
      "select_vrp" => vrp.id.to_s, "select_vrp_name" => vrp.name, "bill_month" => "December",
      "financial_year" => "2026-2027", "status" => "Final Approved"
    }.merge(extra))
  end

  def controller_for(user)
    controller = ModulesController.new
    controller.instance_variable_set(:@current_app_user, user)
    controller.define_singleton_method(:admin_dashboard_user?) { false }
    controller.define_singleton_method(:jeevika_jankar_payment_list_user?) { true }
    controller
  end

  setup do
    @own = create_vrp("Own Jankar", "9876500001")
    @other = create_vrp("Other Jankar", "9876500002")
    @own_bill = bill_for(@own)
    # Created by a User whose id equals this Jeevika Jankar's id.
    @other_bill = bill_for(@other, "created_by_id" => @own.id.to_s)
    @jj = controller_for({ "record_type" => "Vrp", "id" => @own.id.to_s, "name" => @own.name })
  end

  test "a Jeevika Jankar sees only their own bill" do
    assert @jj.send(:jeevika_jankar_bill_record_visible?, @own_bill)
    refute @jj.send(:jeevika_jankar_bill_record_visible?, @other_bill)
  end

  test "the payment menu does not let a Jeevika Jankar download other bills" do
    assert @jj.send(:jeevika_jankar_bill_downloadable?, @own_bill)
    refute @jj.send(:jeevika_jankar_bill_downloadable?, @other_bill)
  end

  test "a staff login with the payment menu can still download final approved bills" do
    staff = controller_for({ "record_type" => "User", "id" => "999999", "name" => "Finance" })
    staff.define_singleton_method(:module_cluster_visible_vrp_id?) { |_id| false }
    assert staff.send(:jeevika_jankar_bill_downloadable?, @other_bill)
  end
end
