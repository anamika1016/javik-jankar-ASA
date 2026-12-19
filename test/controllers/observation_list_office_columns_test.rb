require "test_helper"

# The Jeevika Jankar Observation List named the Jeevika Jankar but not the
# office the bill belongs to, so a reader could not tell two offices apart.
# TO Name and FCO Name are read from jeevika_bill_summary - the same helper the
# Bill List uses - so the two screens can never disagree about one bill.
class ObservationListOfficeColumnsTest < ActionDispatch::IntegrationTest
  setup do
    @admin = User.create!(user_name: "obs_admin", password: "secret",
      first_name: "Obs", last_name: "Admin", user_type: "admin", status: "Active")
    post login_path, params: { login: "obs_admin", password: "secret" }
  end

  def bill(to:, fco:, name: "Umesh Pusam", month: "October", observations: nil)
    ModuleRecord.create!(module_slug: "jeevika-jankar-bill-process", data: {
      "select_vrp_name" => name, "bill_month" => month,
      "financial_year" => "2026-2027", "to" => to, "fco" => fco,
      "status" => "Final Approved", "total_amount" => "5000",
      "observations" => observations || {
        "timely_activity_reporting" => "needs_improvement",
        "farmer_engagement_skill" => "good",
        "module_subject_knowledge" => "needs_improvement",
        "iec_demo_material_usage" => "needs_improvement",
        "training_module_delivery" => "needs_improvement"
      }
    })
  end

  def list(params = {})
    get module_path("jeevika-jankar-observation-list"), params: params
    assert_response :success
    response.body
  end

  def rows
    @controller.view_assigns["observation_rows"]
  end

  test "the list shows the TO and FCO columns" do
    bill(to: "TO-Bichhiya", fco: "Mandla - FCO")

    body = list(bill_month: "October")

    assert_includes body, "<th>TO Name</th>"
    assert_includes body, "<th>FCO Name</th>"
  end

  test "a row carries its own office names" do
    bill(to: "TO-Bichhiya", fco: "Mandla - FCO")

    list(bill_month: "October")

    assert_equal "TO-Bichhiya", rows.first[:to_name]
    assert_equal "Mandla - FCO", rows.first[:fco_name]
  end

  test "two offices stay apart on the same month" do
    bill(to: "TO-Bichhiya", fco: "Mandla - FCO", name: "Umesh Pusam")
    bill(to: "TO-Lanjigarh", fco: "Bhawanipatna - FCO", name: "Arun Majhi")

    list(bill_month: "October")

    pairs = rows.map { |row| [row[:jeevika_jankar_name], row[:to_name], row[:fco_name]] }
    assert_includes pairs, ["Umesh Pusam", "TO-Bichhiya", "Mandla - FCO"]
    assert_includes pairs, ["Arun Majhi", "TO-Lanjigarh", "Bhawanipatna - FCO"]
  end

  # The values must be the ones the Bill List would print for the same bill.
  test "the office names match what the Bill List reads" do
    record = bill(to: "TO-Bichhiya", fco: "Mandla - FCO")
    list(bill_month: "October")

    summary = @controller.send(:jeevika_bill_summary, ModuleEntry.find(record.id))

    assert_equal summary[:to], rows.first[:to_name]
    assert_equal summary[:fco], rows.first[:fco_name]
  end

  # A bill that names no office must not blank the row out.
  test "a bill with no office reads as a dash" do
    ModuleRecord.create!(module_slug: "jeevika-jankar-bill-process", data: {
      "select_vrp_name" => "No Office JJ", "bill_month" => "October",
      "status" => "Final Approved",
      "observations" => { "farmer_engagement_skill" => "good" }
    })

    list(bill_month: "October")

    assert_equal "-", rows.first[:to_name]
    assert_equal "-", rows.first[:fco_name]
  end

  test "the export carries both columns in the same order" do
    bill(to: "TO-Bichhiya", fco: "Mandla - FCO")
    list(bill_month: "October")

    headers, export_rows = @controller.send(:jeevika_jankar_observation_export_rows)

    assert_equal ["Jeevika Jankar Name", "TO Name", "FCO Name", "Bill Month"], headers.first(4)
    assert_equal ["Umesh Pusam", "TO-Bichhiya", "Mandla - FCO", "October"], export_rows.first.first(4)
  end

  # The header and the body must stay the same width, or the table skews.
  test "the header and a row have the same number of cells" do
    bill(to: "TO-Bichhiya", fco: "Mandla - FCO")

    body = list(bill_month: "October")
    table = body[/<table[^>]*id="jeevika_observation_table".*?<\/table>/m]

    head = table[/<thead>.*?<\/thead>/m].scan(/<th[\s>]/).size
    first_row = table[/<tbody>.*?<tr>(.*?)<\/tr>/m, 1].scan(/<td[\s>]/).size

    assert_equal head, first_row,
      "the body has #{first_row} cells against #{head} headers"
  end

  # The empty-state row spans the whole table.
  test "the empty row spans every column" do
    body = list(bill_month: "October")
    table = body[/<table[^>]*id="jeevika_observation_table".*?<\/table>/m]

    head = table[/<thead>.*?<\/thead>/m].scan(/<th[\s>]/).size
    colspan = table[/colspan="(\d+)"/, 1].to_i

    assert_equal head, colspan,
      "the \"No observation saved yet.\" row spans #{colspan} of #{head} columns"
  end
end
