# Cache dashboard aggregates and lightweight billing summaries. Each request
# checks source revisions, and
# fully scoped SQL is part of the key so filters and office access stay separate.
class DashboardSqlCache
  # Cache keys embed a live source revision, so values invalidate as soon as
  # source rows change. A local store therefore preserves the same result while
  # avoiding a Solid Cache database round trip for every dashboard cache hit.
  STORE = ActiveSupport::Cache::MemoryStore.new(size: 64.megabytes)
  TABLES = %w[afls target_mappings vrps module_entries].freeze

  def source_revision
    revision
  end

  def select_all(sql)
    key = ["jj-dashboard-aggregates-v2", revision, Digest::SHA256.hexdigest(sql)]
    rows = DashboardCacheFill.synchronize(key) do
      STORE.fetch(key, expires_in: 2.minutes) do
        ActiveRecord::Base.connection.select_all(sql).to_a
      end
    end
    rows.deep_dup
  end

  private

  def revision
    @revision ||= begin
      stamp = ModuleRecordReadVersion.read(dependencies: %w[afls target_mappings vrps])
      return @revision = stamp if stamp

      # Keep row counts in the revision so deletes invalidate cached dashboard
      # results too. MAX(updated_at) alone cannot detect deletion of an older row.
      expressions = TABLES.flat_map do |table|
        ["(SELECT COUNT(*) FROM #{table}) AS #{table}_count",
         "(SELECT COALESCE(MAX(updated_at)::text, '') FROM #{table}) AS #{table}_updated"]
      end
      ActiveRecord::Base.connection.select_one("SELECT #{expressions.join(', ')}").values.join("/")
    end
  end
end
