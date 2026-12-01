require "test_helper"

class Api::V1::JeevikaJankarMasterCacheTest < ActiveSupport::TestCase
  self.fixture_table_names = []

  test "cached master rows use the fast path on cache miss and hit" do
    month = ModuleEntry.create!(module_slug: "month-master", data: { "month_name" => "Cache Month", "status" => "Active" })
    controller = Api::V1::JeevikaJankarMastersController.new
    controller.params = ActionController::Parameters.new
    previous_cache = Rails.cache
    previous_caching = Rails.application.config.action_controller.perform_caching
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    Rails.application.config.action_controller.perform_caching = true

    environment = Rails.env
    environment.define_singleton_method(:test?) { false }
    controller.define_singleton_method(:fallback_master_rows) { |*| raise "cache fast path unexpectedly fell back" }
    first = controller.send(:cached_master_rows, "months", "month-master", %w[month_name financial_year status])
    second = controller.send(:cached_master_rows, "months", "month-master", %w[month_name financial_year status])
    assert_equal first, second
    assert_equal "Cache Month", first.find { |row| row[:id] == month.id }.fetch("month_name")
  ensure
    environment&.singleton_class&.remove_method(:test?) if environment&.singleton_class&.instance_methods(false)&.include?(:test?)
    Rails.cache = previous_cache
    Rails.application.config.action_controller.perform_caching = previous_caching
  end
end
