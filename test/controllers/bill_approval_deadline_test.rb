require "test_helper"

# A month's bill can be approved until the Bill Approval Deadline day of the
# next month (no day = no lock); always-open positions can approve any time.
class BillApprovalDeadlineTest < ActiveSupport::TestCase
  Step = Struct.new(:data)
  Bill = Struct.new(:data)

  def lock(approver, today, month: "December", year: "2026-2027")
    BillApprovalDeadline.lock_message(month, year, approver, today: today)
  end

  test "no deadline day means bills can always be approved" do
    assert_nil BillApprovalDeadline.day
    assert_nil lock("Sant Ram Lodhi (FCO-Sitapur)", Date.new(2027, 6, 1))
  end

  test "approval closes after the deadline day of the next month" do
    AppSetting.store!(BillApprovalDeadline::DAY_SETTING, "10")
    assert_nil lock("Sant Ram Lodhi (FCO-Sitapur)", Date.new(2027, 1, 10))
    assert_equal "Approval for December 2026 bills closed on 10 January 2027.",
      lock("Sant Ram Lodhi (FCO-Sitapur)", Date.new(2027, 1, 11))
    assert_equal "Approval for March 2027 bills closed on 10 April 2027.",
      lock("Sant Ram Lodhi (FCO-Sitapur)", Date.new(2027, 4, 11), month: "March")
  end

  test "PD-Finance and PMC-Operation stay open by default, whatever the spelling" do
    AppSetting.store!(BillApprovalDeadline::DAY_SETTING, "10")
    today = Date.new(2027, 2, 1)
    assert_nil lock("Prabhajot Singh (PD-Finance)", today)
    assert_nil lock("Anurag Patel (PMC-Oprection)", today)
    assert_nil lock("Someone (PMC Operation)", today)
    refute_nil lock("Vedantika Sadangi (Agrinomist)", today)
  end

  test "saved open positions replace the defaults" do
    AppSetting.store!(BillApprovalDeadline::DAY_SETTING, "10")
    BillApprovalDeadline.store_open_positions!(["Agrinomist"])
    today = Date.new(2027, 2, 1)
    assert_nil lock("Vedantika Sadangi (Agrinomist)", today)
    refute_nil lock("Prabhajot Singh (PD-Finance)", today)
    BillApprovalDeadline.store_open_positions!([])
    assert_equal [], BillApprovalDeadline.open_positions
  end

  test "a month's own last date wins over the day" do
    AppSetting.store!(BillApprovalDeadline::DAY_SETTING, "10")
    BillApprovalDeadline.month_list.store!("2026-11", Date.new(2027, 1, 20))
    assert_nil lock("X (FCO-Sitapur)", Date.new(2027, 1, 20), month: "November")
    assert_equal "Approval for November 2026 bills closed on 20 January 2027.",
      lock("X (FCO-Sitapur)", Date.new(2027, 1, 21), month: "November")
  end

  test "a month's own last date locks even without a deadline day" do
    BillApprovalDeadline.month_list.store!("2026-12", Date.new(2027, 1, 5))
    refute_nil lock("X (FCO-Sitapur)", Date.new(2027, 1, 6))
    assert_nil lock("X (FCO-Sitapur)", Date.new(2027, 1, 6), month: "November")
  end

  test "the controller checks the current step's approver" do
    AppSetting.store!(BillApprovalDeadline::DAY_SETTING, "10")
    controller = ModulesController.new
    bill = Bill.new({ "bill_month" => "December", "financial_year" => "2026-2027" })
    travel_to(Date.new(2027, 1, 11)) do
      refute_nil controller.send(:jeevika_bill_approval_lock_message, bill, Step.new({ "approver_approved_by" => "A (FCO-Sitapur)" }))
      assert_nil controller.send(:jeevika_bill_approval_lock_message, bill, Step.new({ "approver_approved_by" => "B (PD-Finance)" }))
      assert_nil controller.send(:jeevika_bill_approval_lock_message, bill, nil)
    end
  end

  test "position is read from the brackets" do
    assert_equal "PD-Finance", BillApprovalDeadline.position_of("Prabhajot Singh (PD-Finance)")
    assert_equal "", BillApprovalDeadline.position_of("No Position")
  end
end
