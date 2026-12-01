require "test_helper"

class ModuleReferenceOptionRenderTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = []

  test "village dropdown uses the first reference for duplicate normalized gram labels" do
    older = ModuleEntry.create!(module_slug: "gram-panchayat-master",
      data: { "gram_panchayat_name" => "Case Village GP" }, created_at: 2.minutes.ago)
    newer = ModuleEntry.create!(module_slug: "gram-panchayat-master",
      data: { "gram_panchayat_name" => "case village gp" }, created_at: 1.minute.ago)
    admin = User.create!(user_name: "reference_render_admin", password: "secret",
      first_name: "Admin", user_type: "admin", status: "Active")
    post login_path, params: { login: admin.user_name, password: "secret" }
    get module_path("village-master")
    assert_response :success

    options = Nokogiri::HTML(response.body).css('select[name="module_record[gram_panchayat]"] option')
    matched = options.select { |option| option["value"].to_s.downcase == "case village gp" }
    assert_not_empty matched
    assert matched.all? { |option| option["data-reference-id"] == newer.id.to_s },
      "the newest first reference must win for both case variants, not #{older.id}"
  end
end
