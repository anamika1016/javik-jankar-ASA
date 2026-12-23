require "test_helper"

# A Jeevika Jankar disappears from the Bill Process dropdown once they already
# have a bill for the selected month. This documents exactly which bills block.
class JeevikaBillDuplicateGuardTest < ActiveSupport::TestCase
  setup do
    @controller = ModulesController.new
    @controller.define_singleton_method(:model_ready?) { |_| true }
    @controller.define_singleton_method(:params) { {} }
  end

  def bill(vrp_id:, month: "September", **data)
    ModuleRecord.create!(module_slug: "jeevika-jankar-bill-process",
                         data: { "select_vrp" => vrp_id.to_s, "bill_month" => month }.merge(data))
  end

  def blocked_vrp_ids
    @controller.send(:jeevika_jankar_existing_bill_keys).map { |item| item[:vrp_id] }
  end

  test "an existing bill for the month hides that Jeevika Jankar" do
    bill(vrp_id: 93)
    assert_includes blocked_vrp_ids, "93"
  end

  test "a bill for another month does not hide them" do
    bill(vrp_id: 93, month: "August")
    keys = @controller.send(:jeevika_jankar_existing_bill_keys)
    assert_equal ["August"], keys.map { |item| item[:month] }
  end

  test "a deleted or inactive bill stops blocking" do
    bill(vrp_id: 93, "deleted" => "true")
    bill(vrp_id: 94, "record_state" => "Inactive")
    assert_empty blocked_vrp_ids
  end

  # The dropdown keys ask "does this bill still own its month", which is a
  # narrower question than the one the dashboards ask about which bills to
  # count. A rejected bill is finished: that month is billed again from
  # scratch, as a new bill carrying a new invoice number.
  test "a rejected bill does not block re-billing" do
    bill(vrp_id: 93, "status" => "Rejected by Second Approver")

    assert_empty blocked_vrp_ids,
      "a rejected bill must not stop the month being billed again"
  end

  # A returned bill is not finished. It goes back to be corrected and re-sent
  # under its own invoice number, so the month is still taken. This used to be
  # read as finished: on production a second November bill was raised while the
  # first was waiting to be corrected, the first was then re-sent and approved,
  # and four Jeevika Jankars ended up with two live bills each.
  test "a returned bill still holds the month" do
    bill(vrp_id: 94, "status" => "Returned by First Approver")

    assert_equal %w[94], blocked_vrp_ids,
      "the returned bill is edited and re-sent, so no second bill may be raised"
  end

  test "retiring a returned bill is what frees its month" do
    bill(vrp_id: 94, "status" => "Returned by First Approver", "record_state" => "Inactive")

    assert_empty blocked_vrp_ids
  end
end
