require "test_helper"

class DashboardOfficeAliasReuseTest < ActiveSupport::TestCase
  setup do
    DashboardFcoDirectory::Store.reset
    DashboardFcoDirectory::Store.offices = [
      { id: "1004", name: "Sausar", raw_name: "Sausar", aliases: ["Sausar"], farmer_master: true }
    ]
    @controller = DashboardReportsController.new
  end

  teardown { DashboardFcoDirectory::Store.reset }

  test "office aliases retain exact values and order while repeated panels reuse normalization" do
    expected = ["fco-c sausar", "sausar", "1004", "fco-sausar"]
    assert_equal expected, aliases_for("FCO-C Sausar")
    calls = 0
    trace = TracePoint.new(:call) do |event|
      calls += 1 if event.self == AgreementVrpScope && event.method_id == :office_key
    end
    trace.enable { 100.times { assert_equal expected, aliases_for("FCO-C Sausar") } }
    assert_equal 0, calls, "warm office aliases must not normalize every target again"
    assert_equal ["1004", "sausar", "fco-c sausar", "fco-sausar"], aliases_for("1004")
    assert_equal [], aliases_for(nil, "", [nil, "  "])
    assert_equal ["false"], aliases_for(false)
    assert_equal ["unknown"], aliases_for([" Unknown ", ["UNKNOWN"]])
  end

  test "callers can mutate inputs and outputs without contaminating another panel" do
    input = +"FCO-C Sausar"
    expected = aliases_for(input)
    returned = aliases_for(input)
    returned.first.replace("Changed")
    returned.clear
    input.replace("Different")
    assert_equal expected, aliases_for("FCO-C Sausar")
    assert_equal ["different"], aliases_for(input)
  end

  test "a replaced directory snapshot and another controller do not reuse old aliases" do
    original = aliases_for("1004")
    DashboardFcoDirectory::Store.offices = [
      { id: "1004", name: "New Office", raw_name: "New Office", aliases: ["New Office"], farmer_master: true }
    ]
    updated = aliases_for("1004")
    assert_not_equal original, updated
    assert_includes updated, "new office"
    assert_not_includes updated, "sausar"
    other = DashboardReportsController.new
    assert_equal updated, other.send(:training_fcoc_filter_values, "1004")
  end

  private

  def aliases_for(*values)
    @controller.send(:training_fcoc_filter_values, *values)
  end
end
