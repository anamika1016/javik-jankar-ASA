# RAILS_ENV=test DATABASE_URL=<isolated jj_performance_test_* database> bundle exec rails runner script/november_performance_audit.rb
# Synthetic, rollback-only comparison against HEAD. Never runs external HTTP.
require "open3"
require "securerandom"
abort "Use an isolated test database" unless Rails.env.test? && ActiveRecord::Base.connection.current_database.start_with?("jj_performance_test_")

source, status = Open3.capture2("git", "show", "HEAD:app/services/module_record_read_query.rb")
raise "Baseline unavailable" unless status.success?
eval(source.sub("class ModuleRecordReadQuery", "class NovemberBaselineReadQuery"), TOPLEVEL_BINDING)
source, status = Open3.capture2("git", "show", "HEAD:app/services/dashboard_sql_cache.rb")
raise "Baseline unavailable" unless status.success?
eval(source.sub("class DashboardSqlCache", "class NovemberBaselineDashboardCache"), TOPLEVEL_BINDING)
source, status = Open3.capture2("git", "show", "HEAD:app/controllers/modules_controller.rb")
raise "Baseline unavailable" unless status.success?
baseline_master = Class.new(ModulesController)
start = source.index("  def cached_location_master_page_attributes(")
finish = source.index("\n  def ", start + 1)
baseline_master.class_eval(source[start...finish])

def measure_november
  GC.start
  allocations = GC.stat(:total_allocated_objects)
  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  value = yield
  [{ ms: ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round(2),
     allocations: GC.stat(:total_allocated_objects) - allocations }, value]
end

report = { note: "Local synthetic component timings, not production page response times", cases: {} }
ActiveRecord::Base.transaction do
  now = Time.current
  ids = ModuleEntry.insert_all!(2000.times.map { |i| { module_slug: "training-form", data: { "trainer_name" => "Trainer #{i}" }, created_at: now - i, updated_at: now } }).rows.flatten
  snapshot = { "photo" => SecureRandom.hex(10000) }
  ModuleEntry.insert_all!(ids.first(500).flat_map do |id|
    %w[Pending Approved Pending].map do |revision_status|
      { module_slug: TrainingEditApproval::SLUG, data: { "record_id" => id.to_s, "status" => revision_status,
        "before" => snapshot, "proposed" => snapshot, "history" => [snapshot] }, created_at: now, updated_at: now }
    end
  end)
  scope = ModuleMirror.read_scope("training-form").where(id: ids)
  before, expected = measure_november { NovemberBaselineReadQuery.admin_training_list_rows(scope) }
  statements = []
  listener = ->(*args) { statements << args.last[:sql] }
  after, actual = measure_november do
    ActiveSupport::Notifications.subscribed(listener, "sql.active_record") { ModuleRecordReadQuery.admin_training_list_rows(scope) }
  end
  raise "Training order or summary changed" unless expected == actual
  report[:cases][:training_2000_rows_1500_large_revisions] = { before: before, after: after, output_equal: true }
  sql = statements.find { |statement| statement.start_with?("WITH page AS") }
  report[:training_query_plan] = ActiveRecord::Base.connection.select_rows("EXPLAIN (ANALYZE, BUFFERS) #{sql}").flatten if sql

  before, = measure_november { 5.times { NovemberBaselineDashboardCache.new.source_revision } }
  after, = measure_november { 5.times { DashboardSqlCache.new.source_revision } }
  report[:cases][:five_dashboard_revision_reads] = { before: before, after: after }

  ModuleEntry.insert_all!(5000.times.map do |i|
    { module_slug: "village-master", data: { "village_name" => "Village #{i}", "gp_code" => "#{10000 + i}",
      "gram_panchayat_name" => "Gram #{i}" }, created_at: now, updated_at: now }
  end)
  previous_cache = Rails.cache
  Rails.cache = ActiveSupport::Cache::MemoryStore.new
  expected = ModulesController.new.send(:build_gram_panchayat_name_lookup)
  raise "Village labels changed" unless expected == ModulesController.new.send(:gram_panchayat_name_lookup)
  before, = measure_november { 5.times { ModulesController.new.send(:build_gram_panchayat_name_lookup) } }
  after, = measure_november { 5.times { ModulesController.new.send(:gram_panchayat_name_lookup) } }
  report[:cases][:five_village_gram_lookup_reads_5000_rows] = { before: before, after: after, output_equal: true }
  make_master = lambda do |klass|
    klass.new.tap do |controller|
      cache = ImmutableCatalogueStore.new(size: 64.megabytes)
      controller.define_singleton_method(:location_catalogue_cache) { cache }
      controller.instance_variable_set(:@slug, "village-master")
      controller.instance_variable_set(:@module, ModulesController::MODULES.fetch("village-master"))
    end
  end
  before, expected = measure_november { make_master.call(baseline_master).send(:cached_location_master_page_attributes, "village-master") }
  after, actual = measure_november { make_master.call(ModulesController).send(:cached_location_master_page_attributes, "village-master") }
  raise "Cold master sorting or values changed" unless expected == actual
  report[:cases][:cold_sorted_village_catalogue_5000_rows] = { before: before, after: after, output_equal: true }
  Rails.cache = previous_cache
  raise ActiveRecord::Rollback
end
puts JSON.pretty_generate(report)
