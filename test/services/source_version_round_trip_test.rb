require "test_helper"

class SourceVersionRoundTripTest < ActiveSupport::TestCase
  setup do
    @row = ModuleEntry.create!(module_slug: "project-master", data: { "project_name" => "Clock check" })
  end

  test "source stamp and live trigger checks use a single query" do
    before = ModuleRecordReadVersion.read(slugs: ["project-master"], dependencies: ["target_mappings"])
    assert before
    queries = []
    observer = ->(*args) { queries << args.last[:sql] if args.last[:sql].start_with?("SELECT") }
    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") do
      assert_equal before, ModuleRecordReadVersion.read(slugs: ["project-master"], dependencies: ["target_mappings"])
    end
    assert_equal 1, queries.size
    assert_includes queries.first, "pg_trigger"
    assert_includes queries.first, "module_record_read_versions"
    @row.update_columns(data: { "project_name" => "Changed without timestamp" })
    refute_equal before, ModuleRecordReadVersion.read(slugs: ["project-master"], dependencies: ["target_mappings"])
  end

  test "disabled dedicated triggers immediately use fallback and rollback restores readiness" do
    connection = ModuleEntry.connection
    before = ModuleRecordReadVersion.read(slugs: ["project-master"])
    table = connection.quote_table_name(ModuleMirror.dedicated_table_for("project-master"))
    connection.transaction(requires_new: true) do
      connection.execute("ALTER TABLE #{table} DISABLE TRIGGER jj_module_entries_versions_update")
      assert_nil ModuleRecordReadVersion.read(slugs: ["project-master"])
      assert_nil ModuleRecordReadVersion.read
      assert_equal "fallback", ModuleRecordReadVersion.fetch(slugs: ["project-master"]) { "fallback" }
      raise ActiveRecord::Rollback
    end
    assert_equal before, ModuleRecordReadVersion.read(slugs: ["project-master"])
  end

  test "dependency readiness stays live without disabling independent module caches" do
    before = ModuleRecordReadVersion.read(slugs: ["project-master"])
    with_dependency = ModuleRecordReadVersion.read(slugs: ["project-master"], dependencies: ["target_mappings"])
    ModuleEntry.connection.transaction(requires_new: true) do
      ModuleEntry.connection.execute("ALTER TABLE target_mappings DISABLE TRIGGER jj_module_entry_dependency_changed")
      assert_nil ModuleRecordReadVersion.read(slugs: ["project-master"], dependencies: ["target_mappings"])
      assert_nil ModuleRecordReadVersion.read(dependencies: ["target_mappings"])
      assert_equal before, ModuleRecordReadVersion.read(slugs: ["project-master"])
      raise ActiveRecord::Rollback
    end
    assert_equal with_dependency, ModuleRecordReadVersion.read(slugs: ["project-master"], dependencies: ["target_mappings"])
  end

  test "global scoped and empty source signatures retain their invalidation boundaries" do
    inputs = [nil, [], ["project-master"], ["state-master"], ["project-master", "project-master"]]
    before = inputs.map { |slugs| ModuleRecordReadVersion.read(slugs: slugs) }
    assert before.all?
    assert_equal before[2], before[4]
    @row.update_columns(data: { "project_name" => "Updated" })
    after = inputs.map { |slugs| ModuleRecordReadVersion.read(slugs: slugs) }
    refute_equal before[0], after[0]
    assert_equal before[1], after[1]
    refute_equal before[2], after[2]
    assert_equal before[3], after[3]
    assert_equal after[2], after[4]
  end
end
