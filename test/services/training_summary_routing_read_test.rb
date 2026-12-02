require "test_helper"
require "timeout"

class TrainingSummaryRoutingReadTest < ActiveSupport::TestCase
  def admin
    { "id" => 999999, "record_type" => "User", "user_type" => "admin" }
  end

  def pending_data(office)
    {
      "status" => "Pending", "step" => 0, "approval_role" => nil,
      "approvers" => [], "approver_identities" => [],
      "before" => { "fco_name" => office, "photo_front_view" => ["x" * 1_000_000] },
      "proposed" => { "description" => "Keep proposal", "photo_back_view" => ["y" * 1_000_000] },
      "evidence" => [{ "base64" => "z" * 1_000_000 }], "history" => [],
      "legacy_metadata" => [false, nil, { "keep" => 12 }], "requester" => admin
    }
  end

  test "unchanged routing locks scalar inputs without hydrating complete evidence or writing" do
    data = pending_data("FCO-Empty Summary Audit")
    revision = ModuleEntry.create!(module_slug: TrainingEditApproval::SLUG, data: data)
    queries = []
    observer = ->(*args) { queries << args.last[:sql] unless args.last[:name] == "SCHEMA" }
    result = nil
    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") do
      result = TrainingEditApproval.summaries_for(admin, pending_only: true).find { |row| row.id == revision.id }
    end
    assert_equal data.except("before", "proposed", "evidence", "history"), result.data
    assert_predicate result, :readonly?
    assert_equal data, revision.reload.data
    assert queries.any? { |sql| sql.include?("FOR UPDATE") && sql.include?(TrainingEditApproval::ENTRY_TABLE) }
    refute queries.any? { |sql| sql.start_with?("UPDATE", "INSERT") }
    refute queries.any? { |sql| sql.include?("payload_text AS data") }
    refute queries.any? { |sql| sql.match?(/SELECT "module_entries"\.\* FROM "module_entries"/) }
  end

  test "a later staff assignment retains full snapshots and follows the original routing write" do
    office = "FCO-Later Summary Audit"
    data = pending_data(office)
    revision = ModuleEntry.create!(module_slug: TrainingEditApproval::SLUG, data: data)
    TrainingEditApproval.summaries_for(admin, pending_only: true)
    approver = User.create!(user_name: "summary_audit_approver", password: "secret", first_name: "Approver",
      office_name: office, role: "Agronomist", status: "Active")
    result = TrainingEditApproval.summaries_for(admin, pending_only: true).find { |row| row.id == revision.id }
    assert_equal "agronomist", result.data["approval_role"]
    assert_equal ["User:#{approver.id}"], result.data["approver_identities"]
    saved = revision.reload.data
    %w[before proposed evidence history legacy_metadata].each { |key| assert_equal data[key], saved[key] }
  end

  test "a decision after summary capture is read under the source lock and never rerouted" do
    revision = ModuleEntry.create!(module_slug: TrainingEditApproval::SLUG, data: pending_data("FCO-Decided Summary Audit"))
    summary = TrainingEditApproval.summary_scope.find(revision.id)
    revision.update!(data: revision.data.merge("status" => "Approved"))
    TrainingEditApproval.refresh_summary_routing!(summary, staff_catalogue: [])
    assert_equal "Approved", summary.data["status"]
    assert_equal "Approved", revision.reload.data["status"]
    assert_nil summary.data["approval_role"]
  end

  test "repeated routing locks bypass the SQL query cache" do
    revision = ModuleEntry.create!(module_slug: TrainingEditApproval::SLUG, data: pending_data("FCO-Uncached Summary Audit"))
    summary = TrainingEditApproval.summary_scope.find(revision.id)
    queries = []
    observer = ->(*args) { queries << args.last if args.last[:sql].include?("FOR UPDATE") }
    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") do
      ModuleEntry.cache do
        2.times { TrainingEditApproval.refresh_summary_routing!(summary, staff_catalogue: []) }
      end
    end
    assert_equal 2, queries.size
    refute queries.any? { |query| query[:cached] }
  end

  test "owner routing keeps its priority and a changed owner still records reassignment history" do
    office = "FCO-Owner Summary Audit"
    owners = %w[First Second].map do |name|
      User.create!(user_name: "summary_owner_#{name.downcase}", password: "secret", first_name: name,
        office_name: office, role: "Agronomist", status: "Active")
    end
    vrp = Vrp.new(name: "Summary JJ", aadhar_no: "123456789012", account_no: "123", address: "Address",
      branch: "Branch", date_of_birth: Date.new(1990, 1, 1), date_of_joining: Date.current,
      email: "summary-jj@example.test", experience_in_years: 0, father_husband_name: "Father",
      gender: 1, ifsc_code: "TEST0123456", mobile_no: "9876543210", office_detail_id: 0, to_office_detail_id: 0,
      fcoc: office, created_by_type: "User", created_by_id: owners.first.id)
    vrp.save!(validate: false)
    data = pending_data(office)
    data["before"]["jeevika_jankar_id"] = vrp.id.to_s
    data["before"]["target_mapping_id"] = "999999"
    queries = []
    observer = ->(*args) { queries << args.last[:sql] if args.last[:sql].start_with?("SELECT") }
    routing = nil
    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") do
      routing = TrainingEditApproval.automatic_routing(data["before"], data["requester"])
    end
    assert_equal 1, queries.count { |sql| sql.include?('FROM "vrps"') }
    assert_equal 0, queries.count { |sql| sql.include?('FROM "target_mappings"') }
    data.merge!(routing)
    revision = ModuleEntry.create!(module_slug: TrainingEditApproval::SLUG, data: data)
    first = TrainingEditApproval.summaries_for(admin, pending_only: true).find { |row| row.id == revision.id }
    assert_equal data.except("before", "proposed", "evidence", "history"), first.data
    assert_equal data, revision.reload.data
    vrp.update_column(:created_by_id, owners.last.id)
    second = TrainingEditApproval.summaries_for(admin, pending_only: true).find { |row| row.id == revision.id }
    assert_equal ["User:#{owners.last.id}"], second.data["approver_identities"]
    saved = revision.reload.data
    assert_equal "jeevika_jankar_owner", saved["approval_role"]
    assert_equal "reassigned", saved["history"].last["action"]
    %w[before proposed evidence].each { |key| assert_equal data[key], saved[key] }
  end
end

class TrainingSummaryRoutingConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false
  self.fixture_table_names = []

  test "summary routing waits for an in-flight decision and reads the committed result" do
    revision = ModuleEntry.create!(module_slug: TrainingEditApproval::SLUG, data: {
      "status" => "Pending", "step" => 0, "approval_role" => nil,
      "approvers" => [], "approver_identities" => [], "before" => {}, "history" => []
    })
    summary = TrainingEditApproval.summary_scope.find(revision.id)
    locked, release, reader_pid = Queue.new, Queue.new, Queue.new
    writer = Thread.new do
      ModuleEntry.connection_pool.with_connection do
        record = ModuleEntry.find(revision.id)
        record.with_lock do
          record.update!(data: record.data.merge("status" => "Approved"))
          locked << true
          release.pop
        end
      end
    end
    Timeout.timeout(5) { locked.pop }
    reader = Thread.new do
      ModuleEntry.connection_pool.with_connection do |connection|
        reader_pid << connection.select_value("SELECT pg_backend_pid()")
        TrainingEditApproval.refresh_summary_routing!(summary, staff_catalogue: [])
      end
    end
    pid = Timeout.timeout(5) { reader_pid.pop }
    Timeout.timeout(5) do
      until ModuleEntry.uncached(dirties: false) {
        ModuleEntry.connection.select_value("SELECT cardinality(pg_blocking_pids(#{Integer(pid)})) > 0")
      }
        sleep 0.01
      end
    end
    release << true
    Timeout.timeout(5) { writer.value; reader.value }
    assert_equal "Approved", summary.data["status"]
    assert_equal "Approved", revision.reload.data["status"]
    assert_empty revision.data["history"]
  ensure
    release << true if release
    [writer, reader].compact.each do |thread|
      thread.join(5)
      thread.kill if thread.alive?
    end
    ModuleEntry.where(id: revision.id).delete_all if revision
  end
end
