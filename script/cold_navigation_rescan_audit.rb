# RAILS_ENV=test bundle exec rails runner script/cold_navigation_rescan_audit.rb
# Synthetic cold form comparison; writes roll back and no external HTTP runs.
require "open3"
abort "Use a test database" unless Rails.env.test?
source, status = Open3.capture2("git", "show", "HEAD:app/controllers/users_controller.rb")
raise "Missing baseline user form source" unless status.success?
legacy = Class.new(UsersController)
%w[preload_user_form_module_records! location_catalogue_records].each do |name|
  first = source.index("  def #{name}(") || source.index("  def #{name}\n")
  last = source.index("\n  def ", first + 1)
  legacy.class_eval(source[first...last])
end

def measure_cold_navigation
  queries, hydrated = 0, 0
  sql = ->(*args) { queries += 1 if args.last[:sql].start_with?("SELECT") && !args.last[:cached] && args.last[:name] != "SCHEMA" }
  models = ->(*args) { hydrated += args.last[:record_count] }
  GC.start
  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  allocated = GC.stat(:total_allocated_objects)
  value = nil
  ActiveRecord::Base.uncached do
    ActiveSupport::Notifications.subscribed(sql, "sql.active_record") do
      ActiveSupport::Notifications.subscribed(models, "instantiation.active_record") { value = yield }
    end
  end
  [{ ms: ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round(2),
    queries: queries, hydrated: hydrated, allocations: GC.stat(:total_allocated_objects) - allocated }, value]
end

report = { note: "Local synthetic cold user form; writes rolled back; not production latency" }
ActiveRecord::Base.transaction do
  now = Time.current
  2_000.times.each_slice(250) do |batch|
    ModuleEntry.insert_all!(batch.map do |index|
      { module_slug: "village-master", created_at: now, updated_at: now, data: {
        "state_name" => "Audit State", "district_name" => "Audit District", "block_name" => "Audit Block",
        "gram_panchayat_name" => "Audit GP", "village_name" => "Audit Village #{index}",
        "status" => "Active", "unused_import" => "x" * 10_000 } }
    end)
  end
  before, expected = measure_cold_navigation { legacy.new.send(:build_user_form_options_payload) }
  after, actual = measure_cold_navigation { UsersController.new.send(:build_user_form_options_payload) }
  raise "User form values/order or serialized hierarchy changed" unless expected == actual
  report.merge!(synthetic_villages: 2000, unused_import_bytes: 20_000_000,
    before: before, after: after, outputs_equal: true)
  raise ActiveRecord::Rollback
end
puts JSON.pretty_generate(report)
