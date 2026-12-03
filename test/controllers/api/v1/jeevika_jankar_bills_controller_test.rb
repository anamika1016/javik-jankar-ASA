require "test_helper"

class Api::V1::JeevikaJankarBillsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @admin = User.create!(
      first_name: "Bill", last_name: "Admin", user_name: "api_bill_admin",
      email: "api_bill_admin@example.com", mobile_no: "9876512345", password: "secret",
      user_type: "admin", status: "Active", stakeholder: "PAPL", role: "Admin"
    )
    post api_v1_login_path, params: { login: @admin.user_name, password: "secret" }, as: :json
    @headers = { "Authorization" => "Bearer #{response.parsed_body['token']}" }
  end

  test "bill list supports VRP project and project fields without error" do
    vrp = create_vrp(name: "Bill JJ", user_name: "bill_jj", created_by_id: @admin.id)
    bill = ModuleRecord.create!(module_slug: "jeevika-jankar-bill-process", data: {
      "select_vrp" => vrp.id.to_s,
      "select_vrp_name" => "Bill JJ",
      "financial_year" => "2026-27",
      "bill_month" => "October",
      "vrp_project" => ["VRP Project One"],
      "project" => ["Project Two"],
      "project_master_ids" => %w[11 12],
      "bill_details" => [],
      "status" => "Submitted"
    })

    get "/api/v1/jeevika-jankar-bills", headers: @headers, as: :json

    assert_response :success
    row = response.parsed_body["bills"].find { |item| item["id"] == bill.id }
    assert row
    assert_equal "October", row["bill_month"]
  end

  test "bill list query count stays bounded as bill count grows" do
    vrp = create_vrp(name: "Fast Bill JJ", user_name: "fast_bill_jj", created_by_id: @admin.id)
    20.times do |index|
      ModuleRecord.create!(module_slug: "jeevika-jankar-bill-process", data: {
        "select_vrp" => vrp.id.to_s,
        "select_vrp_name" => "Fast Bill JJ",
        "financial_year" => "2026-27",
        "bill_month" => "October",
        "bill_items" => [{ "main_activity" => "Activity", "activity" => "Work" }],
        "status" => "Submitted #{index}"
      })
    end

    select_count = 0
    callback = lambda do |_name, _start, _finish, _id, payload|
      select_count += 1 if payload[:sql].to_s.match?(/\ASELECT/i) && payload[:name] != "SCHEMA"
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      get "/api/v1/jeevika-jankar-bills", headers: @headers, as: :json
    end

    assert_response :success
    assert_operator select_count, :<=, 25
    assert_equal 20, response.parsed_body["count"]
  end

  test "staff bill visibility has a request context and excludes another coordinator's bills" do
    staff = User.create!(first_name: "Scoped", last_name: "Coordinator", user_name: "api_scoped_cc",
      password: "secret", user_type: "User", role: "Cluster Incharge", status: "Active")
    own = create_vrp(name: "Scoped JJ", user_name: "api_scoped_jj", cluster_incharge: "Scoped Coordinator (Cluster Incharge)")
    outside = create_vrp(name: "Outside JJ", user_name: "api_outside_jj", cluster_incharge: "Different Coordinator (Cluster Incharge)")
    bills = [own, outside].map do |vrp|
      ModuleEntry.create!(module_slug: "jeevika-jankar-bill-process", data: {
        "select_vrp" => vrp.id.to_s, "select_vrp_name" => vrp.name,
        "bill_month" => "October", "status" => "Submitted", "bill_items" => []
      })
    end
    get "/api/v1/jeevika-jankar-bills", headers: { "Authorization" => "Bearer #{ApiAuthToken.encode(staff)}" }, as: :json
    assert_response :success
    assert_equal [bills.first.id], response.parsed_body["bills"].map { |row| row["id"] }
  end

  test "API bill visibility preserves the bill-list transfer menu boundary" do
    staff = User.create!(first_name: "Transfer", last_name: "Reviewer", user_name: "api_transfer_cc",
      password: "secret", user_type: "User", role: "Cluster Incharge", status: "Active")
    bills = ["Bill List", "Training Form"].each_with_index.map do |menu, index|
      vrp = create_vrp(name: "Transferred #{index}", user_name: "api_transferred_#{index}", cluster_incharge: "Other Coordinator")
      ModuleEntry.create!(module_slug: "jeevika-jankar-transfer", data: {
        "user_name" => "Transfer Reviewer", "sidebar_menu" => menu,
        "jeevika_jankar_names" => ["#{vrp.name} - #{vrp.id}"], "status" => "Active"
      })
      ModuleEntry.create!(module_slug: "jeevika-jankar-bill-process", data: {
        "select_vrp" => vrp.id.to_s, "select_vrp_name" => vrp.name,
        "bill_month" => "October", "status" => "Submitted", "bill_items" => []
      })
    end
    get "/api/v1/jeevika-jankar-bills", params: { slug: "training-form" },
      headers: { "Authorization" => "Bearer #{ApiAuthToken.encode(staff)}" }, as: :json
    assert_response :success
    assert_equal [bills.first.id], response.parsed_body["bills"].map { |row| row["id"] }
  end

  private

  def create_vrp(attributes = {})
    defaults = {
      name: "Test JJ", father_husband_name: "Father", gender: :male,
      date_of_birth: Date.new(1990, 1, 1), date_of_joining: Date.current,
      aadhar_no: "123456789012", account_no: "1234567890", bank_name: "Bank",
      branch: "Branch", ifsc_code: "TEST0123456", address: "Address",
      mobile_no: "9876543210", email: "bill_jj@example.com", experience_in_years: 1,
      office_detail_id: 0, to_office_detail_id: 0, vrp_type_ids: [1],
      gram_panchayat_ids: [1], village_ids: [1], is_active: true,
      is_deleted: false, status: 10, password: "secret"
    }
    Vrp.create!(defaults.merge(attributes))
  end
end
