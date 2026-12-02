# RAILS_ENV=test bundle exec rails runner script/navigation_contention_audit.rb
# Local synthetic approval-badge comparison. All writes roll back; no HTTP.
require "open3"
require "securerandom"
abort "Use an isolated test database" unless Rails.env.test?

source, status = Open3.capture2("git", "show", "HEAD:app/services/training_edit_approval.rb")
raise "Baseline source unavailable" unless status.success?
Object.class_eval(source.sub("class TrainingEditApproval", "class NavigationBaselineTrainingApproval"))

def measure_navigation_read
  queries = 0
  instantiated = 0
  observer = ->(*args) { queries += 1 unless args.last[:cached] || %w[SCHEMA TRANSACTION].include?(args.last[:name]) }
  hydration = ->(*args) { instantiated += args.last[:record_count] }
  GC.start
  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  allocations = GC.stat(:total_allocated_objects)
  result = nil
  ActiveSupport::Notifications.subscribed(observer, "sql.active_record") do
    ActiveSupport::Notifications.subscribed(hydration, "instantiation.active_record") do
      ActiveRecord::Base.uncached { result = yield }
    end
  end
  [{ ms: ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round(2),
     queries: queries, instantiated: instantiated, allocations: GC.stat(:total_allocated_objects) - allocations }, result]
end

report = { note: "Local synthetic sidebar routing; writes rolled back; not production request latency" }
ActiveRecord::Base.transaction do
  office = "FCO-Navigation Audit #{SecureRandom.hex(5)}"
  actor = { "id" => 999999, "record_type" => "User", "user_type" => "admin" }
  revisions = 10.times.map do |index|
    ModuleEntry.create!(module_slug: TrainingEditApproval::SLUG, data: {
      "status" => "Pending", "step" => 0, "approvers" => [], "approver_identities" => [], "approval_role" => nil,
      "record_id" => "navigation-audit-#{index}", "requester" => actor,
      "before" => { "fco_name" => office, "photo_front_view" => [SecureRandom.hex(150_000)] },
      "proposed" => { "photo_front_view" => [SecureRandom.hex(150_000)] },
      "evidence" => [{ "base64" => SecureRandom.hex(150_000) }], "history" => []
    })
  end
  saved = revisions.map(&:data)
  before, expected = measure_navigation_read { NavigationBaselineTrainingApproval.summaries_for(actor, pending_only: true).map { |row| [row.id, row.data] } }
  after, actual = measure_navigation_read { TrainingEditApproval.summaries_for(actor, pending_only: true).map { |row| [row.id, row.data] } }
  raise "Approval summary output changed" unless expected == actual
  raise "Snapshot/evidence data changed" unless revisions.map { |revision| revision.reload.data } == saved
  report.merge!(synthetic_revisions: revisions.size, uploaded_snapshot_bytes: 9_000_000,
    before: before, after: after, outputs_equal: true, source_payloads_unchanged: true)
  raise ActiveRecord::Rollback
end
puts JSON.pretty_generate(report)
