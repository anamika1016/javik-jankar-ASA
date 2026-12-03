require "test_helper"

class TrainingRoutingSummaryCacheTest < ActiveSupport::TestCase
  self.use_transactional_tests = false
  self.fixture_table_names = []

  setup do
    TrainingEditApproval::ROUTING_SUMMARY_CACHE.clear
    @revision = ModuleEntry.create!(module_slug: TrainingEditApproval::SLUG, data: {
      "status" => "Pending", "step" => 0, "approval_role" => "agronomist",
      "approvers" => ["Reviewer"], "approver_identities" => ["User:991001"], "requester_identity" => "User:991002"
    })
  end

  teardown do
    ModuleEntry.where(id: @revision.id).delete_all if @revision
    ModuleEntry.where(id: Array(@source_rows)).delete_all if @source_rows
    TrainingEditApproval::ROUTING_SUMMARY_CACHE.clear
  end

  def reviewer(id = 991001)
    { "id" => id, "record_type" => "User", "user_type" => "User" }
  end

  test "viewers reuse one routed snapshot while visibility and mutable outputs remain isolated" do
    first = TrainingEditApproval.summaries_for(reviewer, pending_only: true).find { |row| row.id == @revision.id }
    assert first
    first.data["approvers"].clear
    queries = []
    observer = ->(*args) { queries << args.last[:sql] if args.last[:sql].start_with?("SELECT") }
    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") do
      refute TrainingEditApproval.summaries_for(reviewer(991003), pending_only: true).any? { |row| row.id == @revision.id }
      other_type = reviewer.merge("record_type" => "ModuleRecord")
      refute TrainingEditApproval.summaries_for(other_type, pending_only: true).any? { |row| row.id == @revision.id }
      again = TrainingEditApproval.summaries_for(reviewer, pending_only: true).find { |row| row.id == @revision.id }
      assert_equal ["Reviewer"], again.data["approvers"]
      assert_predicate again, :readonly?
    end
    refute queries.any? { |sql| sql.include?(TrainingEditApproval::ENTRY_TABLE) }
  end

  test "decisions direct writes and rollback invalidate or bypass cache without publishing transaction data" do
    TrainingEditApproval.summaries_for(reviewer, pending_only: true)
    @revision.update_columns(data: @revision.data.merge("status" => "Approved"))
    refute TrainingEditApproval.summaries_for(reviewer, pending_only: true).any? { |row| row.id == @revision.id }
    ModuleEntry.transaction(requires_new: true) do
      @revision.update_columns(data: @revision.data.merge("status" => "Rejected"))
      row = TrainingEditApproval.summaries_for(reviewer).find { |item| item.id == @revision.id }
      assert_equal "Rejected", row.data["status"]
      raise ActiveRecord::Rollback
    end
    row = TrainingEditApproval.summaries_for(reviewer).find { |item| item.id == @revision.id }
    assert_equal "Approved", row.data["status"]
  end

  test "every table dependency invalidates the routed snapshot immediately" do
    TrainingEditApproval.summaries_for(reviewer, pending_only: true)
    %w[users vrps target_mappings].each do |table|
      before = TrainingEditApproval.routing_summary_version
      ModuleEntry.connection.execute("UPDATE #{ModuleEntry.connection.quote_table_name(table)} SET updated_at = updated_at WHERE FALSE")
      refute_equal before, TrainingEditApproval.routing_summary_version
      queries = []
      observer = ->(*args) { queries << args.last[:sql] if args.last[:sql].start_with?("SELECT") }
      ActiveSupport::Notifications.subscribed(observer, "sql.active_record") do
        assert TrainingEditApproval.summaries_for(reviewer, pending_only: true).any? { |row| row.id == @revision.id }
      end
      assert queries.any? { |sql| sql.include?(TrainingEditApproval::ENTRY_TABLE) }
    end
  end

  test "legacy staff and transfer module writes invalidate routed snapshots" do
    @source_rows = []
    TrainingEditApproval.summaries_for(reviewer, pending_only: true)
    %w[new-user jeevika-jankar-transfer].each do |slug|
      before = TrainingEditApproval.routing_summary_version
      row = ModuleEntry.create!(module_slug: slug, data: { "status" => "Inactive", "audit" => @revision.id })
      @source_rows << row.id
      refute_equal before, TrainingEditApproval.routing_summary_version
      assert TrainingEditApproval.summaries_for(reviewer, pending_only: true).any? { |item| item.id == @revision.id }
    end
  end

  test "a write during fill cannot publish the old summary under the old source version" do
    version = TrainingEditApproval.routing_summary_version
    original = TrainingEditApproval.method(:routed_summaries)
    changed = false
    revision = @revision
    TrainingEditApproval.define_singleton_method(:routed_summaries) do |**options|
      rows = original.call(**options)
      unless changed
        changed = true
        revision.update_columns(data: revision.data.merge("status" => "Approved"))
      end
      rows
    end
    TrainingEditApproval.summaries_for(reviewer, pending_only: true)
    key = ["training-routing-summaries-v1", ModuleEntry.connection_pool.db_config.database,
      true, [TrainingEditApproval::ROUTING_SUMMARY_CODE, version]]
    assert_nil TrainingEditApproval::ROUTING_SUMMARY_CACHE.read(key)
    refute TrainingEditApproval.summaries_for(reviewer, pending_only: true).any? { |row| row.id == @revision.id }
  ensure
    TrainingEditApproval.define_singleton_method(:routed_summaries, original) if original
  end
end
