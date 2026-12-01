require "test_helper"

class AdminTrainingPageCacheTest < ActiveSupport::TestCase
  self.use_transactional_tests = false
  self.fixture_table_names = []

  test "admin page cache refreshes after training and approval changes and skips transactions" do
    ModuleRecordReadQuery::ADMIN_TRAINING_PAGE_CACHE.clear
    training = ModuleEntry.create!(module_slug: "training-form", data: { "trainer_name" => "Cache regression" })
    revision = nil
    scope = ModuleMirror.read_scope("training-form").where(id: training.id)
    queries = []
    listener = ->(*args) { queries << args.last[:sql] }
    read = -> { ModuleRecordReadQuery.admin_training_list_rows(scope, cache: true) }

    ActiveSupport::Notifications.subscribed(listener, "sql.active_record") do
      assert_nil read.call.first.last
      assert_nil read.call.first.last
      assert_equal 1, queries.count { |sql| sql.include?("latest_revisions AS MATERIALIZED") }
      assert_empty ModuleRecordReadQuery.admin_training_list_rows(scope, limit: 0, cache: true)
      assert_equal 2, queries.count { |sql| sql.include?("latest_revisions AS MATERIALIZED") }

      training.update!(data: training.data.merge("trainer_name" => "Changed"))
      assert_nil read.call.first.last
      assert_equal 3, queries.count { |sql| sql.include?("latest_revisions AS MATERIALIZED") }

      revision = ModuleEntry.create!(module_slug: TrainingEditApproval::SLUG,
        data: { "record_id" => training.id.to_s, "status" => "Pending" })
      assert_equal revision.id, read.call.first.last.fetch("id")
      revision.update!(data: revision.data.merge("status" => "Approved"))
      assert_equal "Approved", ModuleEntry.instantiate(read.call.first.last).data["status"]

      revision.destroy!
      assert_nil read.call.first.last
      training.destroy!
      assert_empty read.call

      before = queries.count { |sql| sql.include?("latest_revisions AS MATERIALIZED") }
      ModuleEntry.transaction do
        read.call
        read.call
        assert_equal before + 2, queries.count { |sql| sql.include?("latest_revisions AS MATERIALIZED") }
      end
    end
  ensure
    revision&.destroy! if revision&.persisted?
    training&.destroy! if training&.persisted?
    ModuleRecordReadQuery::ADMIN_TRAINING_PAGE_CACHE.clear
  end
end
