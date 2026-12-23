require "test_helper"

# One Jeevika Jankar may have one bill per month, and the two ways a bill can
# come back from approval are not the same thing:
#
#   Returned  the bill is corrected and re-sent, keeping its invoice number.
#             The month is still taken.
#   Rejected  that bill is finished. The month is billed again from scratch,
#             as a new bill with a new invoice number.
#
# The check used to treat both as finished. On production a second November
# bill was raised while the first was only waiting to be corrected; the first
# was then re-sent and approved, and four Jeevika Jankars ended up with two
# live bills each.
#
# The same method feeds the bill form's Jeevika Jankar dropdown, so the list
# the form offers and the error the save raises cannot disagree.
class OneBillPerMonthTest < ActionDispatch::IntegrationTest
  MONTH = "November".freeze

  setup do
    @admin = User.create!(user_name: "dup_admin", password: "secret",
      first_name: "Dup", last_name: "Admin", user_type: "admin", status: "Active")
    post login_path, params: { login: "dup_admin", password: "secret" }
  end

  # The save path and the dropdown both live on ModulesController; params[:id]
  # is what tells the check "this is the bill being edited".
  def modules_controller(editing_id: nil)
    controller = ModulesController.new
    controller.params = ActionController::Parameters.new(id: editing_id)
    controller
  end

  def bill(status:, vrp: "325", month: MONTH, state: "Active", extra: {})
    ModuleRecord.create!(module_slug: "jeevika-jankar-bill-process", data: {
      "select_vrp" => vrp, "select_vrp_name" => "MANISHA CHANDI",
      "bill_month" => month, "financial_year" => "2026-2027",
      "status" => status, "record_state" => state, "grand_total" => "5000"
    }.merge(extra))
  end

  # The check as the save path calls it.
  def blocks?(record, editing_id: nil)
    modules_controller(editing_id: editing_id)
      .send(:jeevika_jankar_bill_holds_month?, ModuleEntry.find(record.id))
  end

  def existing_keys
    modules_controller.send(:build_jeevika_jankar_existing_bill_keys)
  end

  def save_errors(data)
    modules_controller.send(:jeevika_jankar_bill_error_messages, data)
  end

  # --- a live bill holds its month ------------------------------------------

  test "a returned bill still holds the month" do
    record = bill(status: "Returned by Prabhajot Singh (PD-Finance)")

    assert blocks?(record),
      "this is the production case: the month reopened and a second bill was raised"
  end

  test "a rejected bill frees the month for a new one" do
    record = bill(status: "Rejected by Anurag Patel (PMC-Oprection)")

    assert_not blocks?(record),
      "a rejected bill is finished - the month is billed again as a new bill"
  end

  test "a pending bill holds the month" do
    assert blocks?(bill(status: "Pending at Prabhajot Singh (PD-Finance)"))
  end

  test "a final approved bill holds the month" do
    assert blocks?(bill(status: "Final Approved"))
  end

  # --- the ways out ----------------------------------------------------------

  test "an Inactive bill lets the month be billed again" do
    record = bill(status: "Returned by someone", state: "Inactive")

    assert_not blocks?(record),
      "Inactive is how a dead bill is retired - it must free the month"
  end

  test "a deleted bill lets the month be billed again" do
    record = bill(status: "Final Approved", extra: { "deleted" => "true" })

    assert_not blocks?(record)
  end

  test "a bill does not block its own edit" do
    record = bill(status: "Final Approved")

    assert_not blocks?(record, editing_id: record.id.to_s),
      "editing a bill would have reported itself as a duplicate"
  end

  # --- the dropdown reads the same rule --------------------------------------

  test "the dropdown offers the Jeevika Jankar again after a rejection" do
    record = bill(status: "Rejected by Anurag Patel (PMC-Oprection)")

    assert_not_includes existing_keys.map { |k| k[:id] }, record.id.to_s
  end

  test "the dropdown counts a returned bill as taking the month" do
    record = bill(status: "Returned by Prabhajot Singh (PD-Finance)")

    keys = existing_keys

    assert_includes keys.map { |k| k[:id] }, record.id.to_s,
      "the form would still have offered this Jeevika Jankar for November"
  end

  test "the dropdown leaves out an Inactive bill" do
    record = bill(status: "Final Approved", state: "Inactive")

    keys = existing_keys

    assert_not_includes keys.map { |k| k[:id] }, record.id.to_s
  end

  test "the dropdown reports the Jeevika Jankar and the month it holds" do
    bill(status: "Returned by someone", vrp: "325")

    key = existing_keys.first

    assert_equal "325", key[:vrp_id]
    assert_equal MONTH, key[:month]
  end

  # --- a different month or Jeevika Jankar is a different bill ---------------

  test "another month is not blocked" do
    bill(status: "Final Approved", month: "October")

    keys = existing_keys

    assert_equal ["October"], keys.map { |k| k[:month] }
    assert_not_includes keys.map { |k| k[:month] }, MONTH
  end

  test "another Jeevika Jankar is not blocked" do
    bill(status: "Final Approved", vrp: "327")

    keys = existing_keys

    assert_equal ["327"], keys.map { |k| k[:vrp_id] }
  end

  # --- the save path refuses the second bill ---------------------------------
  #
  # Driven through the real request so the check runs exactly as it does for a
  # person clicking Save.

  def post_bill(vrp: "325", month: MONTH)
    post records_module_path("jeevika-jankar-bill-process"), params: {
      module_record: {
        select_vrp: vrp, select_vrp_name: "MANISHA CHANDI",
        bill_month: month, financial_year: "2026-2027", grand_total: "5000"
      }
    }
    [response.body, flash[:alert].to_s].join(" ")
  end

  DUPLICATE = "month ka bill already bana hua hai".freeze

  test "saving a second bill for the month is refused" do
    bill(status: "Returned by Prabhajot Singh (PD-Finance)")

    assert_includes post_bill, DUPLICATE,
      "a second November bill was accepted while the first was only returned"
  end

  test "a rejected bill lets a second one be saved" do
    bill(status: "Rejected by Anurag Patel (PMC-Oprection)")

    assert_not_includes post_bill, DUPLICATE,
      "after a rejection the month must be billable again"
  end

  test "the month is free once the old bill is Inactive" do
    bill(status: "Returned by Prabhajot Singh (PD-Finance)", state: "Inactive")

    assert_not_includes post_bill, DUPLICATE,
      "retiring the old bill must let the month be billed again"
  end

  test "another month is never refused" do
    bill(status: "Returned by Prabhajot Singh (PD-Finance)", month: "October")

    assert_not_includes post_bill(month: MONTH), DUPLICATE
  end

  # --- invoice numbers ------------------------------------------------------
  #
  # A returned bill is corrected in place, so it keeps the number it was issued
  # under. A rejection ends that bill, and its replacement is a new bill, so it
  # takes a new number. Nothing here changes that - it falls out of invoice_no
  # being filled only when it is blank - but it is the reason the two cases are
  # told apart, so it is pinned.

  def normalized(data)
    controller = modules_controller
    controller.define_singleton_method(:jeevika_jankar_vrp_label) { |value| "JJ #{value}" }
    # Stamping the creator reads the signed-in session, which a bare controller
    # has no request for. The invoice number does not depend on it.
    controller.define_singleton_method(:stamp_jeevika_jankar_bill_creator!) { |_| nil }
    controller.send(:normalize_jeevika_jankar_bill_data, data)
  end

  test "a bill being corrected keeps the invoice number it was issued under" do
    data = normalized({ "select_vrp" => "325", "bill_month" => MONTH,
                        "invoice_no" => "JJB-202611030001" })

    assert_equal "JJB-202611030001", data["invoice_no"]
  end

  test "a bill raised after a rejection is given its own number" do
    data = normalized({ "select_vrp" => "325", "bill_month" => MONTH })

    assert data["invoice_no"].present?, "the new bill got no invoice number"
    assert_not_equal "JJB-202611030001", data["invoice_no"]
    assert_match(/\AJJB-\d+\z/, data["invoice_no"])
  end
end
