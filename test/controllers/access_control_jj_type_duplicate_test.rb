require "test_helper"

# A Jeevika Jankar login gets the menus of every active access record with its
# Jeevika Jankar Type, so only one active record per type may exist.
class AccessControlJjTypeDuplicateTest < ActiveSupport::TestCase
  setup do
    @controller = ModulesController.new
    @controller.define_singleton_method(:record_source_slug) { "access-control" }
    @controller.define_singleton_method(:model_ready?) { |_| true }
    @existing = ModuleRecord.create!(module_slug: "access-control", data: {
      "jeevika_jankar_type" => "Jeevika Jankar", "status" => "Active", "sub_module_names" => ["Bill List"]
    })
  end

  def duplicate?(data, **options)
    @controller.send(:duplicate_access_control_record?, data, **options)
  end

  test "a second active record for the same Jeevika Jankar Type is refused" do
    assert duplicate?({ "jeevika_jankar_type" => "jeevika jankar", "status" => "Active" })
    assert duplicate?({ "jeevika_jankar_type" => "Jeevika Jankar", "stakeholder_name" => "ASA", "role" => "FCO-C" })
    assert_match "Jeevika Jankar Type \"Jeevika Jankar\" already exists",
      @controller.send(:access_control_duplicate_message, { "jeevika_jankar_type" => "Jeevika Jankar" })
  end

  test "other types, inactive records and staff records without a type are not blocked by it" do
    refute duplicate?({ "jeevika_jankar_type" => "Senior Jeevika Jankar", "status" => "Active" })
    refute duplicate?({ "jeevika_jankar_type" => "Jeevika Jankar", "status" => "Inactive" })
    refute duplicate?({ "stakeholder_name" => "", "role" => "", "status" => "Active" })
    @existing.update!(data: @existing.data.merge("status" => "Inactive"))
    refute duplicate?({ "jeevika_jankar_type" => "Jeevika Jankar", "status" => "Active" })
  end

  test "editing the record itself is allowed" do
    refute duplicate?(@existing.data.merge("sub_module_names" => ["Payment List"]), except_id: @existing.id, previous_data: @existing.data)
  end

  test "an older duplicate can still have its ticks changed, but not its type moved onto a taken one" do
    older = ModuleRecord.create!(module_slug: "access-control", data: { "jeevika_jankar_type" => "Jeevika Jankar", "status" => "Active" })
    refute duplicate?(older.data.merge("sub_module_names" => ["Bill List"]), except_id: older.id, previous_data: older.data)

    other = ModuleRecord.create!(module_slug: "access-control", data: { "jeevika_jankar_type" => "Senior Jeevika Jankar", "status" => "Active" })
    assert duplicate?(other.data.merge("jeevika_jankar_type" => "Jeevika Jankar"), except_id: other.id, previous_data: other.data)
  end

  test "re-activating an inactive record of a taken type is refused" do
    inactive = ModuleRecord.create!(module_slug: "access-control", data: { "jeevika_jankar_type" => "Jeevika Jankar", "status" => "Inactive" })
    assert duplicate?(inactive.data.merge("status" => "Active"), except_id: inactive.id, previous_data: inactive.data)
  end

  test "deleted records do not count" do
    @existing.update!(data: @existing.data.merge("deleted" => "true"))
    refute duplicate?({ "jeevika_jankar_type" => "Jeevika Jankar", "status" => "Active" })
  end
end
