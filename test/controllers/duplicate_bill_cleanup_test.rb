require "test_helper"

# Four Jeevika Jankars ended up with two live November bills each. A bill that
# was Returned stopped blocking its month, a second bill was raised, and then
# the first one was re-sent and approved - so both went live.
#
# The cleanup keeps the Final Approved bill of each pair and marks the one
# still pending Inactive. Inactive is what the Bill List's own button writes,
# the duplicate guard already skips it, and nothing is deleted - the bill and
# its approval history stay readable.
#
# These tests pin the rule, and pin that it refuses to guess when a pair does
# not look the way it is supposed to.
class DuplicateBillCleanupTest < ActiveSupport::TestCase
  APPROVED = "Final Approved".freeze
  PENDING = "Pending at Prabhajot Singh (PD-Finance)".freeze

  def bill(vrp:, status:, month: "November", year: "2026-2027", state: "Active")
    ModuleRecord.create!(module_slug: "jeevika-jankar-bill-process", data: {
      "select_vrp" => vrp, "select_vrp_name" => "JJ #{vrp}", "bill_month" => month,
      "financial_year" => year, "status" => status, "record_state" => state,
      "grand_total" => "5000"
    })
  end

  # The rule the cleanup script applies, kept here so the test exercises the
  # same decision the script makes.
  def plan
    norm = ->(v) { v.to_s.strip.downcase.gsub(/\s+/, " ") }
    live = ModuleEntry.where(module_slug: "jeevika-jankar-bill-process").reject do |r|
      r.data["record_state"].to_s.casecmp("Inactive").zero? ||
        %w[1 true yes].include?(r.data["deleted"].to_s.downcase)
    end
    deactivate = []
    skipped = []
    live.group_by { |r| [norm.(r.data["select_vrp"]), norm.(r.data["bill_month"]), norm.(r.data["financial_year"])] }
      .select { |_, v| v.size > 1 }
      .each do |key, rows|
        approved, rest = rows.partition { |r| norm.(r.data["status"]) == norm.(APPROVED) }
        if approved.size == 1 && rest.any?
          deactivate.concat(rest)
        else
          skipped << [key, rows, approved.size]
        end
      end
    [deactivate, skipped]
  end

  test "the pending bill of a pair is the one picked" do
    keep = bill(vrp: "325", status: APPROVED)
    drop = bill(vrp: "325", status: PENDING)

    deactivate, skipped = plan

    assert_equal [drop.id], deactivate.map(&:id)
    assert_empty skipped
    assert_not_includes deactivate.map(&:id), keep.id
  end

  test "all four months in the report are handled together" do
    %w[325 327 318 101].each do |vrp|
      bill(vrp: vrp, status: APPROVED)
      bill(vrp: vrp, status: PENDING)
    end

    deactivate, skipped = plan

    assert_equal 4, deactivate.size
    assert_empty skipped
    assert deactivate.all? { |r| r.data["status"] == PENDING }
  end

  # --- it must refuse to guess -----------------------------------------------

  test "a pair with two approved bills is left alone" do
    bill(vrp: "325", status: APPROVED)
    bill(vrp: "325", status: APPROVED)

    deactivate, skipped = plan

    assert_empty deactivate, "the script picked one of two approved bills on its own"
    assert_equal 1, skipped.size
  end

  test "a pair with no approved bill is left alone" do
    bill(vrp: "325", status: PENDING)
    bill(vrp: "325", status: "Pending at Someone Else")

    deactivate, skipped = plan

    assert_empty deactivate, "with nothing approved there is no safe one to keep"
    assert_equal 1, skipped.size
  end

  test "three bills in one month drop the two that are not approved" do
    keep = bill(vrp: "325", status: APPROVED)
    bill(vrp: "325", status: PENDING)
    bill(vrp: "325", status: "Submitted")

    deactivate, = plan

    assert_equal 2, deactivate.size
    assert_not_includes deactivate.map(&:id), keep.id
  end

  # --- nothing outside a duplicate pair may be touched -----------------------

  test "a single bill in a month is never touched" do
    bill(vrp: "325", status: PENDING)
    bill(vrp: "327", status: APPROVED)

    deactivate, skipped = plan

    assert_empty deactivate
    assert_empty skipped
  end

  test "a different month is a different bill" do
    bill(vrp: "325", status: APPROVED, month: "November")
    bill(vrp: "325", status: PENDING, month: "October")

    deactivate, = plan

    assert_empty deactivate, "two months were treated as one"
  end

  test "a different financial year is a different bill" do
    bill(vrp: "325", status: APPROVED, year: "2026-2027")
    bill(vrp: "325", status: PENDING, year: "2025-2026")

    deactivate, = plan

    assert_empty deactivate
  end

  test "an already Inactive bill is not counted as a duplicate" do
    bill(vrp: "325", status: APPROVED)
    bill(vrp: "325", status: PENDING, state: "Inactive")

    deactivate, skipped = plan

    assert_empty deactivate, "the month already has only one live bill"
    assert_empty skipped
  end

  # --- what marking Inactive actually does ------------------------------------

  test "marking it Inactive frees the month and keeps the record" do
    bill(vrp: "325", status: APPROVED)
    drop = bill(vrp: "325", status: PENDING)

    drop.update!(data: drop.data.merge("record_state" => "Inactive"))

    assert ModuleEntry.exists?(drop.id), "the bill must still be readable"
    assert_equal PENDING, drop.reload.data["status"], "its approval status is untouched"
    deactivate, = plan
    assert_empty deactivate, "the month now holds one live bill"
  end
end
