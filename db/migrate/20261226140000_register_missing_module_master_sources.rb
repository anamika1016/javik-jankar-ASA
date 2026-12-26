class RegisterMissingModuleMasterSources < ActiveRecord::Migration[8.1]
  # These forms were introduced after the dedicated-storage cutover. Keep
  # their routing in schema metadata so structure.sql restores can save too.
  SOURCES = {
    "bill-process-deadline" => "module_bill_process_deadlines",
    "crop-season-master" => "module_crop_seasons",
    "crop-type-master" => "module_crop_types",
    "crop-master" => "module_crops",
    "seed-crop-master" => "module_seed_crops",
    "seed-variety-master" => "module_seed_varieties",
    "seed-product-master" => "module_seed_products",
    "unit-master" => "module_units"
  }.freeze
  ACTIVE_SQL = <<~SQL.squish.freeze
    NOT (COALESCE(LOWER(BTRIM(data ->> 'deleted')), '') IN ('1','true','yes','deleted')
      OR COALESCE(LOWER(BTRIM(data ->> 'is_deleted')), '') IN ('1','true','yes','deleted')
      OR COALESCE(LOWER(BTRIM(data ->> 'discarded')), '') IN ('1','true','yes','deleted')
      OR (COALESCE(BTRIM(data ->> 'status'), '') <> '' AND LOWER(BTRIM(data ->> 'status')) <> 'active'))
  SQL

  def up
    # Atomic publication: concurrent saves see either the old schema or the
    # complete set of routes/tables/views/triggers. Do not wait on busy writers.
    execute "SET LOCAL lock_timeout = '3s'"
    routes = select_rows("SELECT slug, table_name FROM module_entry_sources").to_h
    added = SOURCES.reject { |slug, _| routes.key?(slug) }
    return if added.empty?

    added.each do |slug, table|
      create_table table, id: :bigint, default: -> { "nextval('module_entry_id_seq')" } do |t|
        t.string :source_slug, null: false, default: slug
        t.jsonb :data, null: false, default: {}
        t.text :payload_text
        t.timestamps
      end
      execute "ALTER TABLE #{quote_table_name(table)} ADD COLUMN status text GENERATED ALWAYS AS (data ->> 'status') STORED"
      execute "ALTER TABLE #{quote_table_name(table)} ADD COLUMN active boolean GENERATED ALWAYS AS (#{ACTIVE_SQL}) STORED"
      execute "ALTER TABLE #{quote_table_name(table)} ADD COLUMN catalogue_active boolean GENERATED ALWAYS AS (#{ACTIVE_SQL}) STORED"
      add_index table, :created_at
      add_index table, :updated_at
    end

    routes.merge!(added)
    values = routes.sort.map { |slug, table| "(#{connection.quote(slug)}::text, #{connection.quote(table)}::text)" }.join(", ")
    execute "CREATE OR REPLACE VIEW module_entry_sources AS SELECT * FROM (VALUES #{values}) sources(slug, table_name)"

    added.each do |slug, table|
      install_triggers(table)
      # Retain any historic rows with original IDs, payloads and timestamps.
      # Do not write back into the archive or overwrite newer dedicated data.
      execute <<~SQL
        INSERT INTO #{quote_table_name(table)} (id, source_slug, data, payload_text, created_at, updated_at)
        SELECT id, module_slug,
          CASE WHEN jsonb_typeof(data::jsonb) = 'object' THEN data::jsonb ELSE '{}'::jsonb END,
          data, created_at, updated_at
        FROM module_records WHERE module_slug = #{connection.quote(slug)}
        ON CONFLICT (id) DO NOTHING
      SQL
    end
    refresh_views(routes)
    execute "UPDATE module_record_read_versions SET revision = nextval('module_record_read_version_seq') WHERE source_key = 'epoch'"
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "New master tables may contain saved records; preserve them and roll forward"
  end

  private

  def install_triggers(table)
    quoted = quote_table_name(table)
    execute <<~SQL
      CREATE TRIGGER jj_module_entry_prepare BEFORE INSERT OR UPDATE ON #{quoted}
      FOR EACH ROW EXECUTE FUNCTION jj_module_entry_prepare();
      CREATE TRIGGER jj_module_entry_identity_delete AFTER DELETE ON #{quoted}
      FOR EACH ROW EXECUTE FUNCTION jj_module_entry_identity_delete();
    SQL
    { "insert" => "NEW TABLE AS new_rows", "update" => "OLD TABLE AS old_rows NEW TABLE AS new_rows", "delete" => "OLD TABLE AS old_rows" }.each do |event, transition|
      execute <<~SQL
        CREATE TRIGGER jj_module_entries_versions_#{event} AFTER #{event.upcase} ON #{quoted}
        REFERENCING #{transition} FOR EACH STATEMENT EXECUTE FUNCTION jj_module_entries_versions_#{event}();
      SQL
    end
    execute <<~SQL
      CREATE TRIGGER jj_module_entries_versions_truncate AFTER TRUNCATE ON #{quoted}
      FOR EACH STATEMENT EXECUTE FUNCTION jj_module_entries_versions_truncate();
    SQL
  end

  def refresh_views(routes)
    entries = []
    payloads = []
    routes.group_by(&:last).each do |table, sources|
      slug = sources.size == 1 ? "#{connection.quote(sources.first.first)}::text" : "source_slug::text"
      quoted = quote_table_name(table)
      entries << "SELECT id, #{slug} AS module_slug, payload_text AS data, created_at, updated_at, xmin::text AS xmin, ctid::text AS ctid FROM #{quoted}"
      payloads << "SELECT id, #{slug} AS module_slug, data, created_at, updated_at, catalogue_active, active AS record_active FROM #{quoted}"
    end
    { "module_entries" => entries, "module_entry_payloads" => payloads }.each do |view, legs|
      execute <<~SQL
        CREATE OR REPLACE VIEW #{view} AS
        SELECT stored.*, identities.storage_order FROM (#{legs.join(' UNION ALL ')}) stored
        LEFT JOIN module_entry_identities identities ON identities.id = stored.id
      SQL
    end
    execute "ALTER VIEW module_entries ALTER COLUMN id SET DEFAULT nextval('module_entry_id_seq')"
  end
end
