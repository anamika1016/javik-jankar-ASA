# Read projections belong here so lists can avoid loading large JSON payloads
# before the controller has applied the current user's visibility rules.
class ModuleRecordReadQuery
  ADMIN_TRAINING_PAGE_CACHE = ActiveSupport::Cache::MemoryStore.new(size: 8.megabytes)
  # Preserve JSON types and caller ordering without transferring unrelated
  # uploads/history or instantiating a model just to read dropdown fields.
  def self.field_value_rows(scope, keys)
    return [] if keys.empty?

    quoted_keys = keys.map { |key| ModuleEntry.connection.quote(key.to_s) }
    scope.pluck(Arel.sql("json_build_array(#{quoted_keys.map { |key| "data::jsonb -> #{key}" }.join(', ')})"))
  end

  def self.projected_data_rows(scope, keys)
    return [] if keys.empty?

    quoted_keys = keys.map { |key| ModuleEntry.connection.quote(key.to_s) }.join(", ")
    object = "CASE WHEN jsonb_typeof(data::jsonb) = 'object' THEN data::jsonb ELSE '{}'::jsonb END"
    projection = "(SELECT COALESCE(jsonb_object_agg(key, value), '{}'::jsonb) " \
      "FROM jsonb_each(#{object}) WHERE key IN (#{quoted_keys}))"
    scope.pluck(:id, Arel.sql(projection))
  end

  def self.admin_training_list_rows(scope, limit: 100, cache: false)
    connection = ModuleEntry.connection
    # The compatibility `module_entries` view unions every dedicated module
    # table. Using it in each correlated revision lookup makes PostgreSQL
    # repeatedly plan/scan that large UNION for every training row. Query the
    # dedicated edit-request table directly so its record_id/latest index can
    # serve the same lookups; retain the legacy view as the fallback.
    revision_table = ModuleMirror.dedicated_table_for(TrainingEditApproval::SLUG)
    if revision_table.present?
      revisions_table = connection.quote_table_name(revision_table)
      candidates = scope.reselect(:id, :created_at).reorder(nil).to_sql
      # Read the newest revision per record once, rather than probing the
      # revisions table once per training. The latter becomes quadratic when
      # the expression index is missing, invalid, or not chosen by PostgreSQL.
      # Only the selected page needs full revision summaries. Keep ranking and
      # badges in one SQL snapshot.
      sql = <<~SQL.squish
        WITH candidates AS MATERIALIZED (#{candidates}),
        latest_revisions AS MATERIALIZED (
          SELECT DISTINCT ON (revisions.data ->> 'record_id')
            revisions.data ->> 'record_id' AS record_id, revisions.id, revisions.status
          FROM #{revisions_table} revisions
          INNER JOIN candidates relevant_training ON relevant_training.id::text = revisions.data ->> 'record_id'
          ORDER BY revisions.data ->> 'record_id', revisions.id DESC
        ), page AS MATERIALIZED (
          SELECT candidates.id, latest.id AS revision_id,
            CASE WHEN latest.status = 'Pending' THEN 0 ELSE 1 END AS pending_priority,
            COALESCE(FLOOR(EXTRACT(EPOCH FROM candidates.created_at)), 0) AS created_second
          FROM candidates
          LEFT JOIN latest_revisions latest ON latest.record_id = candidates.id::text
          ORDER BY pending_priority, created_second DESC, candidates.id DESC
          LIMIT #{Integer(limit)}
        )
        SELECT page.id AS training_id, revisions.id, revisions.created_at, revisions.updated_at,
          (revisions.data - ARRAY['before', 'proposed', 'evidence', 'history'])::text AS summary_data
        FROM page
        LEFT JOIN #{revisions_table} revisions ON revisions.id = page.revision_id
        ORDER BY page.pending_priority, page.created_second DESC, page.id DESC
      SQL
      # Only the caller's global admin HTML page opts in. Never publish or
      # read shared entries inside a transaction, which could otherwise expose
      # uncommitted training or approval data to another request.
      version = ModuleRecordReadVersion.read(slugs: ["training-form", TrainingEditApproval::SLUG]) if cache && connection.open_transactions.zero?
      rows = if version
        key = ["admin-training-list-v1", connection.pool.db_config.database, Digest::SHA256.hexdigest(sql), version]
        CatalogueReadCache.fetch(ADMIN_TRAINING_PAGE_CACHE, key, version: version,
          current_version: -> { ModuleRecordReadVersion.read(slugs: ["training-form", TrainingEditApproval::SLUG]) },
          expires_in: 10.minutes) { connection.select_all(sql).to_a }.deep_dup
      else
        connection.select_all(sql).to_a
      end
      return rows.map do |row|
        attributes = if row["id"]
          {
            "id" => row["id"], "module_slug" => TrainingEditApproval::SLUG,
            "created_at" => row["created_at"], "updated_at" => row["updated_at"],
            "data" => row["summary_data"]
          }
        end
        [row["training_id"], attributes]
      end
    end

    slug = connection.quote(TrainingEditApproval::SLUG)
    revision_source = "module_entries"
    revision_predicate = "revisions.module_slug = #{slug} AND revisions.data::jsonb ->> 'record_id' = module_entries.id::text"
    revision_status = "revisions.data::jsonb ->> 'status'"
    revision_data = "(revisions.data::jsonb - ARRAY['before', 'proposed', 'evidence', 'history'])::text"
    revision_module_slug = "revisions.module_slug"
    # Match the Ruby list key exactly: latest revision by ID, Pending first,
    # created_at floored to whole seconds (nil means epoch), then ID descending.
    # Training photo/participant JSON is never selected while ranking rows.
    pending = <<~SQL.squish
      CASE WHEN (
        SELECT #{revision_status} FROM #{revision_source} revisions
        WHERE #{revision_predicate}
        ORDER BY revisions.id DESC LIMIT 1
      ) = 'Pending' THEN 0 ELSE 1 END
    SQL
    summary = <<~SQL.squish
      (SELECT json_build_object(
        'id', revisions.id, 'module_slug', #{revision_module_slug},
        'created_at', revisions.created_at, 'updated_at', revisions.updated_at,
        'data', #{revision_data}
      ) FROM #{revision_source} revisions
       WHERE #{revision_predicate}
       ORDER BY revisions.id DESC LIMIT 1)
    SQL
    # Read the selected summaries in the ranking statement's snapshot, so a
    # concurrent decision cannot change badges after pending ordering is set.
    scope.reorder(Arel.sql("#{pending}, COALESCE(FLOOR(EXTRACT(EPOCH FROM module_entries.created_at)), 0) DESC, module_entries.id DESC"))
      .limit(limit).pluck(:id, Arel.sql(summary))
  end

  def self.training_list_candidates(scope)
    omitted_keys = TrainingEditApproval::IMAGE_KEYS + %w[farmer_ids selected_farmer_ids farmers farmer_details]
    quoted_keys = omitted_keys.map { |key| ModuleEntry.connection.quote(key) }.join(",")
    scope.select(:id, :module_slug, :created_at, :updated_at)
      .select("(data::jsonb - ARRAY[#{quoted_keys}])::text AS data")
      .order(created_at: :desc)
  end

  # Dashboard and bill progress calculations inspect only the identifiers,
  # status and training labels below. Training records can additionally hold
  # multiple uploaded photos/documents; loading those JSON values for every
  # monthly calculation creates needless database transfer and Ruby GC work.
  # Removing those payloads directly is materially cheaper than rebuilding a
  # JSON object with jsonb_each/jsonb_object_agg for every training row. The
  # calculation receives the same fields it uses for completion and approval
  # decisions, while harmless legacy metadata remains available for fallback
  # readers.
  def self.training_progress_records(scope)
    omitted_keys = (TrainingEditApproval::IMAGE_KEYS + %w[attachment_upload field_photo farmer_details farmers]).uniq
    quoted_keys = omitted_keys.map { |key| ModuleEntry.connection.quote(key) }.join(",")
    projection = "(COALESCE(module_entries.data::jsonb, '{}'::jsonb) - ARRAY[#{quoted_keys}])::text AS data"

    scope.select(:id, :module_slug, :created_at, :updated_at).select(projection)
  end

  def self.latest_training_revision_summaries(record_ids: nil)
    if record_ids.present?
      # Select the newest revision for each exact text reference.
      ids = Array(record_ids).compact.uniq
      return TrainingEditApproval.summary_scope(ModuleEntry.none) if ids.empty?

      connection = ModuleEntry.connection
      values = ids.map { |id| "(#{connection.quote(id.to_s)}::text)" }.join(", ")
      slug = connection.quote(TrainingEditApproval::SLUG)
      revision_table = ModuleMirror.dedicated_table_for(TrainingEditApproval::SLUG)
      if revision_table.present?
        # Keep the lateral lookup on the dedicated edit-request table. The
        # compatibility module_entries view unions every module table, and
        # probing that view once per training row made this list wait tens of
        # seconds even though only a small page of training IDs was requested.
        table = connection.quote_table_name(revision_table)
        # A lateral LIMIT can walk the ID index once per training when the
        # JSON expression index is unavailable or the planner prefers it.
        # Read matching revisions together so absent references cannot cause
        # repeated full scans (the production log showed 60+ second reads).
        latest_ids_sql = <<~SQL.squish
          SELECT DISTINCT ON (revisions.data ->> 'record_id') revisions.id
          FROM #{table} AS revisions
          INNER JOIN (VALUES #{values}) AS requested(record_id)
            ON revisions.data ->> 'record_id' = requested.record_id
          ORDER BY revisions.data ->> 'record_id', revisions.id DESC
        SQL
        return TrainingEditApproval.summary_scope(
          ModuleMirror.read_scope(TrainingEditApproval::SLUG)
            .where("module_entries.id IN (#{latest_ids_sql})")
        )
      end

      latest_ids_sql = <<~SQL.squish
        SELECT latest.id FROM (VALUES #{values}) AS requested(record_id)
        CROSS JOIN LATERAL (
          SELECT revisions.id FROM module_entries AS revisions
          WHERE revisions.module_slug = #{slug}
            AND revisions.data::jsonb ->> 'record_id' = requested.record_id
          ORDER BY revisions.id DESC LIMIT 1
        ) AS latest
      SQL
      return TrainingEditApproval.summary_scope(ModuleEntry.where("module_entries.id IN (#{latest_ids_sql})"))
    end
    scope = ModuleMirror.read_scope(TrainingEditApproval::SLUG)
    scope = scope.where("data::jsonb ->> 'record_id' IN (?)", record_ids) if record_ids.present?
    # The existing (record_id, id DESC) partial index supports latest-wins.
    # Project large JSON summaries only after choosing each latest revision.
    latest_ids = scope.select("DISTINCT ON ((data::jsonb ->> 'record_id')) id")
      .order(Arel.sql("(data::jsonb ->> 'record_id'), id DESC"))
    TrainingEditApproval.summary_scope(ModuleMirror.read_scope(TrainingEditApproval::SLUG).where(id: latest_ids))
  end

  def self.without_unapproved_training_records(scope, blocked_ids)
    # id::text preserves exact legacy reference matching (including leading
    # zeros/non-numeric references) without PostgreSQL integer coercion.
    ids = blocked_ids.select { |id| id.is_a?(String) }
    ids.empty? ? scope : scope.where.not("module_entries.id::text IN (?)", ids)
  end

  def self.hydrate(records)
    return [] if records.empty?

    by_id = ModuleMirror.read_scope(records.map(&:module_slug)).where(id: records.map(&:id)).index_by(&:id)
    records.filter_map { |record| by_id[record.id] }
  end

  def self.selected_location_records(row_tokens, allowed_slugs:)
    tokens = Array(row_tokens).filter_map do |token|
      slug, id = token.to_s.split(":", 2)
      [slug, id] if allowed_slugs.include?(slug) && id.present?
    end.uniq
    return [] if tokens.empty?

    # Preserve token order, reject wrong-slug IDs, and fetch the selection once.
    by_token = ModuleMirror.read_scope(tokens.map(&:first).uniq)
      .where(id: tokens.map(&:last))
      .index_by { |record| [record.module_slug, record.id.to_s] }
    tokens.filter_map { |slug, id| by_token[[slug, id.to_i.to_s]] }.uniq
  end
end
