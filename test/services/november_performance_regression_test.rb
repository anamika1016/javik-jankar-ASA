require "test_helper"

class NovemberPerformanceRegressionTest < ActiveSupport::TestCase
  self.fixture_table_names = []

  test "native revision reads retain latest status ordering and summary metadata" do
    trainings = 105.times.map do |i|
      ModuleEntry.create!(module_slug: "training-form", created_at: Time.utc(2026, 11, 1) + i / 3,
        data: { "trainer_name" => "Trainer #{i}" })
    end
    revisions = {}
    trainings.first(12).each do |row|
      %w[Pending Approved Pending].each do |status|
        revisions[row.id.to_s] = ModuleEntry.create!(module_slug: TrainingEditApproval::SLUG,
          data: { "record_id" => row.id.to_s, "status" => status,
            "legacy" => [1, false], "before" => { "photo" => "x" * 20000 } })
      end
    end
    [nil, false, {}, [], "pending", " Pending ", "Approved"].each_with_index do |status, index|
      row = trainings[index]
      revisions[row.id.to_s] = ModuleEntry.create!(module_slug: TrainingEditApproval::SLUG,
        data: { "record_id" => row.id, "status" => status })
    end
    ModuleEntry.create!(module_slug: TrainingEditApproval::SLUG,
      data: { "record_id" => "0#{trainings.last.id}", "status" => "Pending" })
    20.times do |index|
      ModuleEntry.create!(module_slug: TrainingEditApproval::SLUG,
        data: { "record_id" => "unrelated-#{index}", "status" => "Pending" })
    end
    scope = ModuleMirror.read_scope("training-form").where(id: trainings.map(&:id))
    expected = trainings.sort_by do |row|
      [revisions[row.id.to_s]&.data&.[]("status") == "Pending" ? 0 : 1, -row.created_at.to_i, -row.id]
    end.first(100)
    statements = []
    observer = ->(*args) { statements << args.last[:sql] }
    selected = nil
    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") do
      selected = ModuleRecordReadQuery.admin_training_list_rows(scope)
    end
    ranking_sql = statements.find { |sql| sql.include?("latest_revisions AS MATERIALIZED") }
    assert ranking_sql, "revision ranking should read latest revisions in one set-based pass"
    refute_match(/LEFT JOIN LATERAL/i, ranking_sql)
    assert_match(/INNER JOIN candidates relevant_training/i, ranking_sql)
    assert_equal expected.map(&:id), selected.map(&:first)
    selected.each do |id, attributes|
      revision = revisions[id.to_s]
      if revision
        assert_equal revision.data.except("before", "proposed", "evidence", "history"), ModuleEntry.instantiate(attributes).data
      else
        assert_nil attributes
      end
    end
    [nil, trainings.map(&:id)].each do |ids|
      actual = ModuleRecordReadQuery.latest_training_revision_summaries(record_ids: ids)
        .index_by { |row| row.data["record_id"].to_s }
      revisions.each { |key, row| assert_equal row.id, actual.fetch(key).id }
      refute actual.key?("0#{trainings.last.id}") if ids
    end
    blocked = TrainingEditApproval.read_unapproved_revision_rows("NULL")
      .filter_map { |record_id, status, _| record_id if status != "Approved" }
    revisions.each do |key, row|
      assert_equal(row.data["status"] != "Approved", blocked.include?(key))
    end
  end

  test "dashboard revisions avoid source scans and invalidate timestamp preserving writes" do
    # A schema-only test database has no seeded epoch until its first source
    # write. Exercise the production trigger before measuring warm reads.
    ActiveRecord::Base.connection.execute("UPDATE target_mappings SET updated_at = updated_at WHERE FALSE")
    first = DashboardSqlCache.new.source_revision
    queries = []
    observer = ->(*args) { queries << args.last[:sql] }
    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") { assert_equal first, DashboardSqlCache.new.source_revision }
    refute queries.any? { |sql| sql.match?(/SELECT (?:COUNT|COALESCE\(MAX)/i) && sql.include?("FROM module_entries") }
    ActiveRecord::Base.connection.execute("UPDATE target_mappings SET updated_at = updated_at WHERE FALSE")
    refute_equal first, DashboardSqlCache.new.source_revision
    scoped = ModuleRecordReadVersion.read(slugs: ["village-master"], dependencies: ["target_mappings"])
    ActiveRecord::Base.connection.execute("UPDATE target_mappings SET updated_at = updated_at WHERE FALSE")
    refute_equal scoped, ModuleRecordReadVersion.read(slugs: ["village-master"], dependencies: ["target_mappings"])
  end

  test "cached village gram labels refresh after edits" do
    previous = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    row = ModuleEntry.create!(module_slug: "gram-panchayat-master", data: { "gp_code" => "12345", "gram_panchayat_name" => "Original" })
    assert_equal "Original", ModulesController.new.send(:gram_panchayat_name_lookup)["12345"]
    statements = []
    observer = ->(*args) { statements << args.last[:sql] }
    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") do
      assert_equal "Original", ModulesController.new.send(:gram_panchayat_name_lookup)["12345"]
    end
    refute statements.any? { |sql| sql.include?("jsonb_object_agg") }
    row.update!(data: row.data.merge("gram_panchayat_name" => "Changed"))
    assert_equal "Changed", ModulesController.new.send(:gram_panchayat_name_lookup)["12345"]
  ensure
    Rails.cache = previous
  end

  test "lightweight attendance returns the same counts without copying uploads" do
    row = ModuleEntry.new(id: 1, updated_at: Time.current, data: {
      "male_count" => " 2 ", "female_count" => "3", "selected_farmer_ids" => [1, "1", "2"],
      "photo_front_view" => ["x" * 100000]
    })
    expected = TrainingParticipantCounts.for_session([row])
    actual = TrainingParticipantCounts.for_session([row], counts_only: true)
    %w[male_count female_count farmer_count total_farmer_count].each { |key| assert_equal expected[key], actual[key] }
    refute actual.key?("photo_front_view")
    assert_equal " 2 ", row.data["male_count"]
  end

  test "cold master pages and cached reference options preserve labels order and refresh" do
    previous = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    records = %w[Zulu Alpha Beta].map do |label|
      ModuleEntry.create!(module_slug: "gram-panchayat-master", data: { "gram_panchayat_name" => label, "unused" => "x" * 10000 })
    end
    make = lambda do |slug|
      ModulesController.new.tap do |controller|
        controller.instance_variable_set(:@slug, slug)
        controller.instance_variable_set(:@module, ModulesController::MODULES.fetch(slug))
        controller.params = ActionController::Parameters.new(slug: slug)
        controller.request = ActionDispatch::TestRequest.create
      end
    end
    controller = make.call("gram-panchayat-master")
    expected = controller.send(:cached_location_master_records, "gram-panchayat-master")
      .sort_by { |record| controller.send(:module_record_sort_value, record) }.map(&:attributes)
    actual = controller.send(:cached_location_master_page_attributes, "gram-panchayat-master")
      .map { |attributes| ModuleEntry.instantiate(attributes).attributes }
    assert_equal expected, actual
    expected_options = ModuleMirror.rows_for(["gram-panchayat-master"]).map do |row|
      { id: row.id.to_s, label: row.data["gram_panchayat_name"], record_type: "ModuleRecord" }
    end
    assert_equal expected_options, make.call("village-master").send(:module_field_reference_options, "Gram Panchayat")
    records.first.update!(data: { "gram_panchayat_name" => "Changed" })
    assert_equal "Changed", make.call("village-master").send(:module_field_reference_options, "Gram Panchayat").find { |option| option[:id] == records.first.id.to_s }[:label]
  ensure
    Rails.cache = previous
  end
end
