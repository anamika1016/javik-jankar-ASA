require "test_helper"

class TrainingStaffCatalogueReadTest < ActiveSupport::TestCase
  test "dedicated staff catalogue retains complete legacy metadata and identity types" do
    row = ModuleEntry.create!(module_slug: "new-user", data: {
      "user_name" => "catalogue_staff", "first_name" => "Legacy", "last_name" => "Staff",
      "status" => "Inactive", "role" => "Agronomist", "office_name" => "FCO-C Sausar",
      "legacy_metadata" => { "flags" => [false, nil, 12] }, "id" => "old-payload-id"
    })
    queries = []
    observer = ->(*args) { queries << args.last[:sql] if args.last[:sql].start_with?("SELECT") }
    result = nil
    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") do
      result = TrainingStaffScope.staff_catalogue
    end
    entry = result.find { |item| item["record_type"] == "ModuleRecord" && item["id"] == row.id }
    assert_equal row.data.merge("id" => row.id, "record_type" => "ModuleRecord"), entry
    assert_empty TrainingStaffScope.staff("FCO-C Sausar", :agronomist, catalogue: [entry])
    dedicated_table = ModuleMirror.dedicated_table_for("new-user")
    assert queries.any? { |sql| sql.include?(%Q{FROM "#{dedicated_table}"}) }
    refute queries.any? { |sql| sql.match?(/FROM "module_entries"(?: WHERE|$)/) }
  end
end
