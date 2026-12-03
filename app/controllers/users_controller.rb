class UsersController < ApplicationController
  # Projected location row: answers to id and data like a ModuleRecord does.
  LocationRecord = Struct.new(:id, :data)
  LOCATION_ROW_KEYS = %w[state_name state_id state_code district_name district_id district_code
    block_name cd_block_name block_id block_code cd_block_code
    gram_panchayat_name gram_panchayat_id gram_panchayat_code gp_code gram_code
    gp_name gram_name village_name village_id village_code].to_h { |key| [key.freeze, key.to_sym] }.freeze
  # The user-management form opens several master tables at once.  Rails.cache
  # is database-backed in production, which meant even a warm cache added a
  # database request while the server was already saturated.  The source
  # revision remains part of the key, preserving the existing invalidation and
  # option values while making warm reads process-local.
  # Allow the escaped catalogue plus dropdowns to remain in the bounded store.
  USER_FORM_OPTIONS_MEMORY_CACHE = ImmutableCatalogueStore.new(size: 64.megabytes)
  FORM_OPTION_SLUGS = %w[
    stakeholder-master stakeholder-role role-name user-management-role person-type
    state-master district-master block-master gram-panchayat-master village-master
    lg-directory-list parent-office-add office-category-add office-mapping-add ics-master
  ].freeze

  before_action :set_user, only: [:edit, :update, :destroy, :toggle_status, :set_status]
  before_action :load_form_options, only: [:new, :edit]

  def index
    @users = User.order(created_at: :desc)
  end

  def new
    @user = User.new(status: "Active")
  end

  def create
    @user = User.new(user_params)

    if @user.password != params.dig(:user, :confirmed_password).to_s
      flash.now[:alert] = "Password and Confirmed Password must match."
      load_form_options
      render :new, status: :unprocessable_entity
      return
    end

    if @user.save
      redirect_to users_path, notice: "User saved successfully."
    else
      flash.now[:alert] = @user.errors.full_messages.to_sentence
      load_form_options
      render :new, status: :unprocessable_entity
    end
  end

  def edit; end

  def update
    if user_params[:password].to_s != params.dig(:user, :confirmed_password).to_s
      flash.now[:alert] = "Password and Confirmed Password must match."
      load_form_options
      render :edit, status: :unprocessable_entity
      return
    end

    if @user.update(user_params)
      refresh_current_user_session_if_needed
      redirect_to users_path, status: :see_other, notice: "User updated successfully."
    else
      flash.now[:alert] = @user.errors.full_messages.to_sentence
      load_form_options
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    @user.destroy
    redirect_to users_path, status: :see_other, notice: "User deleted successfully."
  end

  def toggle_status
    next_status = @user.status == "Inactive" ? "Active" : "Inactive"
    @user.update(status: next_status)
    redirect_to users_path, status: :see_other, notice: "Status changed to #{next_status}."
  end

  def set_status
    next_status = params[:status].presence_in(["Active", "Inactive"]) || "Active"
    @user.update(status: next_status)
    redirect_to users_path, status: :see_other, notice: "Status changed to #{next_status}."
  end

  private

  def set_user
    @user = User.find(params[:id])
  end

  def user_params
    permitted = params.require(:user).permit(
      :stakeholder, :stakeholder_role, :role, :state, :district, :block, :gram_panchayat, :village,
      :parent_office, :office_category, :office_name, :sub_office_name, :office, :full_address, :pincode, :first_name, :last_name,
      :gender, :email, :password, :user_name, :mobile_no,
      :user_type, :user_management_role, :person_type, :role_name, :status
    )
    permitted[:office] = permitted[:sub_office_name].presence || permitted[:office_name].presence || permitted[:office]
    permitted
  end

  def load_form_options
    @gender_options = ["Male", "Female", "Other"]
    @user_type_options = ["Admin", "User"]
    @status_options = ["Active", "Inactive"]
    user_form_options_payload.each { |name, value| instance_variable_set("@#{name}", value) }
    @location_hierarchy_browser_attribute = @location_hierarchy_browser_attribute.html_safe
  end

  def user_form_options_payload
    return empty_user_form_options_payload unless defined?(ModuleRecord) && ModuleEntry.table_exists?

    version = user_form_catalogue_revision
    cache_key = ["users/form-options-v4", ModuleEntry.connection_pool.db_config.database, version]
    ReadStageTrace.measure("user.form_options") do
      CatalogueReadCache.fetch(user_form_options_cache, cache_key,
        version: version, current_version: -> { user_form_catalogue_revision },
        shared: shared_form_catalogue_cache) do
        build_user_form_options_payload
      end.deep_dup
    end
  end

  def user_form_catalogue_revision
    version = ModuleRecordReadVersion.read(slugs: FORM_OPTION_SLUGS)
    return version if version

    # Tuple identity also detects imports preserving timestamps and repeated
    # writes in one transaction. Keep this reader fresh for cold-fill checks.
    ModuleEntry.where(module_slug: FORM_OPTION_SLUGS)
      .pick(Arel.sql("MD5(COALESCE(STRING_AGG(id::text || ':' || xmin::text || ':' || ctid::text, ',' ORDER BY id), ''))"))
  end

  def user_form_options_cache
    Rails.env.test? ? Rails.cache : USER_FORM_OPTIONS_MEMORY_CACHE
  end

  def build_user_form_options_payload
    preload_user_form_module_records!
    @location_hierarchy_mappings = location_hierarchy_mappings

    {
      stakeholder_options: module_record_options("stakeholder-master", "stakeholder_name_in_english"),
      stakeholder_role_options: module_record_options("stakeholder-role", "stakeholder_role"),
      role_options: module_record_options("role-name", "role_name"),
      user_management_role_options: module_record_options("user-management-role", "user_management_role"),
      person_type_options: module_record_options("person-type", "person_type"),
      role_management_mappings: role_management_mappings,
      state_options: module_record_options("state-master", "state_name"),
      district_options: module_record_options("district-master", "district_name"),
      block_options: module_record_options(["block-master", "lg-directory-list"], ["block_name", "block", "cd_block_name"]),
      gram_panchayat_options: (
        module_record_options("gram-panchayat-master", ["gram_panchayat_name", "gram_panchayat", "gp_name", "gram_name", "name"]) +
        module_record_options("lg-directory-list", ["gram_panchayat", "gp_code"])
      ).compact_blank.uniq,
      village_options: module_record_options(["village-master", "lg-directory-list"], ["village_name", "village", "name"]),
      location_hierarchy_browser_attribute: String.new(ERB::Util.html_escape(ERB::Util.json_escape(@location_hierarchy_mappings.to_json))),
      parent_office_options: module_record_options("parent-office-add", ["parent_office_name", "parent_category"]),
      office_name_options: module_record_options("office-category-add", ["office_name", "category_name"]),
      office_category_mappings: office_category_mappings,
      sub_office_name_options: module_record_options("office-mapping-add", ["sub_office_name", "office_mapping", "office"]),
      ics_options: module_record_options("ics-master", "ics_name")
    }
  end

  def empty_user_form_options_payload
    {
      stakeholder_options: [], stakeholder_role_options: [], role_options: [],
      user_management_role_options: [], person_type_options: [], role_management_mappings: [],
      state_options: [], district_options: [], block_options: [], gram_panchayat_options: [],
      village_options: [], location_hierarchy_browser_attribute: "[]", parent_office_options: [],
      office_name_options: [], office_category_mappings: [], sub_office_name_options: [], ics_options: []
    }
  end

  # Masters that have a table of their own are read from it: rows come back
  # already filtered to active and ordered newest first, off indexed columns
  # instead of a JSON payload parsed per row in Ruby. They answer to `id`,
  # `data`, `module_slug` and `created_at` exactly like a ModuleRecord, so
  # every label-derivation rule downstream of here is untouched.
  #
  # Safe to read because the sync trigger is in db/structure.sql, so it exists
  # in every database including ones built with db:schema:load -- an edit made
  # with update_columns, update_all or raw SQL reaches the mirror before this
  # form's cache revision moves. Slugs not moved across keep their old query.
  def preload_user_form_module_records!
    @ordered_user_form_records = {}
    @location_catalogue_records = {}
    mirrored, remaining = ModuleMirror.partition(FORM_OPTION_SLUGS)
    location_slugs = mirrored & ModulesController::LOCATION_MODULE_SLUGS
    records = ModuleMirror.records_for(mirrored - location_slugs)

    if location_slugs.any?
      # The same location masters feed both dropdown labels and the browser
      # hierarchy. Previously full import payloads were hydrated here, then
      # every location table was queried/projected a second time below.
      connection = ModuleEntry.connection
      keys = LOCATION_PROJECTION_KEYS.map { |key| connection.quote(key) }.join(", ")
      projection = <<~SQL.squish
        CASE WHEN jsonb_typeof(data::jsonb) = 'object' THEN
          (SELECT COALESCE(jsonb_object_agg(key, value), '{}'::jsonb)
           FROM jsonb_each(data::jsonb) WHERE key IN (#{keys}))
        ELSE data::jsonb END
      SQL
      scope = ModuleMirror.projection_scope(slugs: location_slugs).where(record_active: true).catalogue_order
      scope.pluck(:id, :module_slug, :created_at, :updated_at, Arel.sql(projection)).each do |id, slug, created_at, updated_at, data|
        records << ModuleMirror::Row.new(id, slug, data, created_at, updated_at)
        # Match jsonb_strip_nulls(jsonb_build_object(...)) from the old
        # hierarchy query, including nested object nulls and array values.
        if ModuleMirror.model_for(slug)
          hierarchy_data = data.is_a?(Hash) ? strip_location_object_nulls(data) : {}
          (@location_catalogue_records[slug] ||= []) << LocationRecord.new(id, hierarchy_data)
        end
      end
      location_slugs.each do |slug|
        @location_catalogue_records[slug] ||= [] if ModuleMirror.model_for(slug)
      end
    end

    if remaining.any?
      records += ModuleMirror.read_scope(remaining)
        .where.not("COALESCE(LOWER(BTRIM(data::jsonb ->> 'deleted')), '') IN (?)", %w[1 true yes deleted])
        .where.not("COALESCE(LOWER(BTRIM(data::jsonb ->> 'is_deleted')), '') IN (?)", %w[1 true yes deleted])
        .where.not("COALESCE(LOWER(BTRIM(data::jsonb ->> 'discarded')), '') IN (?)", %w[1 true yes deleted])
        .where("COALESCE(BTRIM(data::jsonb ->> 'status'), '') = '' OR LOWER(BTRIM(data::jsonb ->> 'status')) = 'active'")
        .order(created_at: :desc)
        .to_a
    end

    @user_form_module_records = records.group_by(&:module_slug)
  end

  def strip_location_object_nulls(value)
    case value
    when Hash
      value.each_with_object({}) do |(key, item), result|
        result[key] = strip_location_object_nulls(item) unless item.nil?
      end
    when Array then value.map { |item| strip_location_object_nulls(item) }
    else value
    end
  end

  def user_form_module_records(module_slugs)
    slugs = Array(module_slugs).dup.freeze
    if @user_form_module_records
      @ordered_user_form_records ||= {}
      rows = @ordered_user_form_records[slugs] ||= slugs
          .flat_map { |slug| @user_form_module_records.fetch(slug, []) }
          .sort_by(&:created_at)
          .reverse
      return rows.dup
    end

    ModuleMirror.read_scope(slugs).order(created_at: :desc).to_a
  end

  def module_record_options(module_slug, field_key)
    return [] unless defined?(ModuleRecord) && ModuleEntry.table_exists?

    field_keys = Array(field_key)
    user_form_module_records(module_slug)
      .select { |record| active_module_record?(record) }
      .filter_map do |record|
        if ["gram-panchayat-master", "lg-directory-list"].include?(module_slug)
          gram_panchayat_name_from_record(record)
        else
          first_present_data(record, *field_keys)
        end
      end
      .uniq
  end

  def role_management_mappings
    return [] unless defined?(ModuleRecord) && ModuleEntry.table_exists?

    stakeholder_role_mappings = user_form_module_records("stakeholder-role")
      .select { |record| active_module_record?(record) }
      .flat_map do |record|
        stakeholder_role = first_present_data(record, "stakeholder_role").to_s.strip
        parent_office = first_present_data(record, "parent_office", "parent_category", "office_name", "office").to_s.strip
        office_name = first_present_data(record, "office_name", "office").to_s.strip
        mapping_labels_for_option(stakeholder_role, :stakeholder_role).map do |stakeholder_role_label|
          {
            stakeholder: first_present_data(record, "stakeholder_category", "stakeholder_name", "stakeholder").to_s.strip,
            stakeholder_role: stakeholder_role,
            stakeholder_role_label: stakeholder_role_label,
            parent_office: parent_office,
            office_category: parent_office,
            office_name: office_name,
            office: office_name,
            role: "",
            role_label: "",
            role_name: "",
            role_name_label: "",
            user_management_role: "",
            user_management_role_label: "",
            person_type: "",
            person_type_label: ""
          }
        end
      end

    role_mappings = user_form_module_records("role-name")
      .select { |record| active_module_record?(record) }
      .flat_map do |record|
        role = first_present_data(record, "role_name").to_s.strip
        mapping_labels_for_option(role, :role).map do |role_label|
          {
            stakeholder: first_present_data(record, "stakeholder_category", "stakeholder_name", "stakeholder").to_s.strip,
            stakeholder_role: first_present_data(record, "stakeholder_role").to_s.strip,
            role: role,
            role_label: role_label,
            role_name: "",
            role_name_label: "",
            user_management_role: "",
            user_management_role_label: "",
            person_type: "",
            person_type_label: ""
          }
        end
      end

    user_management_role_mappings = user_form_module_records("user-management-role")
      .select { |record| active_module_record?(record) }
      .flat_map do |record|
        user_management_role = first_present_data(record, "user_management_role").to_s.strip
        mapping_labels_for_option(user_management_role, :user_management_role).map do |user_management_role_label|
          {
            stakeholder: first_present_data(record, "stakeholder_category", "stakeholder_name", "stakeholder").to_s.strip,
            stakeholder_role: first_present_data(record, "stakeholder_role").to_s.strip,
            role: first_present_data(record, "role", "role_name").to_s.strip,
            role_name: "",
            role_name_label: "",
            user_management_role: user_management_role,
            user_management_role_label: user_management_role_label,
            person_type: "",
            person_type_label: ""
          }
        end
      end

    person_type_mappings = user_form_module_records("person-type")
      .select { |record| active_module_record?(record) }
      .flat_map do |record|
        person_type = first_present_data(record, "person_type").to_s.strip
        mapping_labels_for_option(person_type, :person_type).map do |person_type_label|
          {
            stakeholder: first_present_data(record, "stakeholder_category", "stakeholder_name", "stakeholder").to_s.strip,
            stakeholder_role: first_present_data(record, "stakeholder_role").to_s.strip,
            role: first_present_data(record, "role", "role_name").to_s.strip,
            role_name: "",
            role_name_label: "",
            user_management_role: first_present_data(record, "user_management_role").to_s.strip,
            person_type: person_type,
            person_type_label: person_type_label
          }
        end
      end

    (stakeholder_role_mappings + role_mappings + user_management_role_mappings + person_type_mappings)
      .reject { |mapping| mapping[:stakeholder_role].blank? && mapping[:role].blank? && mapping[:role_name].blank? && mapping[:user_management_role].blank? && mapping[:person_type].blank? }
      .uniq
  end

  def mapping_labels_for_option(value, _attribute)
    return [] if value.blank?

    [value]
  end

  def registered_names_for_option(attribute, value)
    return [] if value.blank?

    (
      registered_vrp_names_for_option(attribute, value) +
      registered_user_names_for_option(attribute, value) +
      registered_module_user_names_for_option(attribute, value)
    ).compact_blank.uniq
  end

  def registered_vrp_names_for_option(attribute, value)
    return [] unless defined?(Vrp) && Vrp.table_exists?
    return [] unless Vrp.column_names.include?(attribute.to_s)

    Vrp.where(attribute => value).order(updated_at: :desc).filter_map { |vrp| vrp.name.presence }
  end

  def registered_user_names_for_option(attribute, value)
    return [] unless defined?(User) && User.table_exists?
    return [] unless User.column_names.include?(attribute.to_s)

    User.where(attribute => value).order(updated_at: :desc).filter_map { |user| user.full_name.presence || user.user_name.presence }
  end

  def registered_module_user_names_for_option(attribute, value)
    return [] unless defined?(ModuleRecord) && ModuleEntry.table_exists?

    key = attribute.to_s
    ModuleEntry
      .where(module_slug: "new-user")
      .order(updated_at: :desc)
      .select { |record| active_module_record?(record) && record.data[key].to_s.strip.casecmp(value.to_s.strip).zero? }
      .filter_map { |record| [record.data["first_name"], record.data["last_name"]].compact_blank.join(" ").presence || record.data["user_name"].presence }
  end

  def first_present_data(record, *keys)
    data = record.data
    keys.each do |key|
      value = data[key]
      return value if value.present?
    end
    nil
  end

  def active_module_record?(record)
    data = record.data
    return false if truthy_module_flag?(data["deleted"]) ||
      truthy_module_flag?(data["is_deleted"]) ||
      truthy_module_flag?(data["discarded"])

    status = data["status"].to_s.strip
    return true if status.blank?

    status.casecmp("Active").zero?
  end

  def truthy_module_flag?(value)
    return false if value.nil? || value == false

    case value.to_s.strip.downcase
    when "1", "true", "yes", "deleted" then true
    else false
    end
  end

  def gram_panchayat_name_from_record(record)
    first_non_code_data(record, "gram_panchayat_name", "gram_panchayat", "gram_panchayat_id", "gp_name", "gram_name", "name", "gp_code", "gram_code")
  end

  def first_non_code_data(record, *keys)
    data = record.data
    first_value = nil
    keys.each do |key|
      value = data[key].to_s.strip
      next if value.blank?

      first_value ||= value
      return value unless code_like_location_value?(value)
    end
    first_value
  end

  def code_like_location_value?(value)
    value.to_s.strip.match?(/\A[\d\s.\/-]+\z/)
  end

  def office_category_mappings
    return [] unless defined?(ModuleRecord) && ModuleEntry.table_exists?

    user_form_module_records(["office-category-add", "office-mapping-add"])
      .select { |record| active_module_record?(record) }
      .map do |record|
        office_category = first_present_data(record, "office_category", "category_name")
        office_name = first_present_data(record, "office_name", "office")
        if record.module_slug == "office-category-add"
          office_category = office_name if office_category.blank?
          office_name = ""
        elsif record.module_slug == "office-mapping-add"
          office_category = office_name if office_category.blank?
          office_name = first_present_data(record, "sub_office_name", "office_mapping", "office").to_s.strip
        end

        {
          stakeholder: first_present_data(record, "stakeholder_category", "stakeholder_name", "stakeholder").to_s.strip,
          parent_office: first_present_data(record, "parent_category", "parent_office", "parent_office_name").to_s.strip,
          office_category: office_category.to_s.strip,
          office_name: office_name.to_s.strip,
          office: office_name.presence || office_category.to_s.strip,
          office_level: first_present_data(record, "office_level").to_s.strip
        }
      end
      .reject { |mapping| mapping[:office_category].blank? && mapping[:office_name].blank? }
      .uniq
  end

  # Every key this builder and its helpers read off a location payload. Only
  # these are fetched, so a row's unrelated import columns are never carried
  # into Ruby just to be ignored.
  LOCATION_PROJECTION_KEYS = (
    LOCATION_ROW_KEYS.keys +
    %w[state district block gram_panchayat village name title
       deleted is_deleted discarded status]
  ).uniq.freeze

  def location_hierarchy_mappings
    return [] unless defined?(ModuleRecord) && ModuleEntry.table_exists?

    states = location_catalogue_records("state-master").map do |record|
      location_row(record, state: first_present_data(record, "state_name"))
    end

    districts = location_catalogue_records("district-master").map do |record|
      location_row(record,
        state: first_present_data(record, "state_name", "state", "state_code"),
        district: first_present_data(record, "district_name"))
    end

    blocks = location_catalogue_records("block-master").map do |record|
      location_row(record,
        state: first_present_data(record, "state_name", "state", "state_code"),
        district: first_present_data(record, "district_name", "district", "district_code"),
        block: first_present_data(record, "block_name"))
    end

    gram_panchayats = location_catalogue_records("gram-panchayat-master").map do |record|
      location_row(record,
        state: first_present_data(record, "state_name", "state", "state_code"),
        district: first_present_data(record, "district_name", "district", "district_code"),
        block: first_present_data(record, "block_name", "cd_block_name", "block", "block_code"),
        gram_panchayat: gram_panchayat_name_from_record(record))
    end

    villages = location_catalogue_records("village-master").map do |record|
      location_row(record,
        state: first_present_data(record, "state_name", "state", "state_code"),
        district: first_present_data(record, "district_name", "district", "district_code"),
        block: first_present_data(record, "block_name", "cd_block_name", "block", "block_code"),
        gram_panchayat: gram_panchayat_name_from_record(record),
        village: first_present_data(record, "village_name", "village", "name"))
    end

    lg_directory_rows = location_catalogue_records("lg-directory-list").map do |record|
      location_row(record,
        state: first_present_data(record, "state", "state_name"),
        district: first_present_data(record, "district", "district_name"),
        block: first_present_data(record, "block", "cd_block_name"),
        gram_panchayat: gram_panchayat_name_from_record(record),
        village: first_present_data(record, "village", "village_name"))
    end

    deduplicate_location_rows(states + districts + blocks + gram_panchayats + villages + lg_directory_rows)
  end

  def deduplicate_location_rows(rows)
    rows.uniq do |row|
      %i[state district block gram_panchayat village]
        .map { |key| row[key].to_s.strip.downcase }
    end
  end

  def active_records_for_location(module_slug)
    user_form_module_records(module_slug)
      .select { |record| active_module_record?(record) }
  end

  # Same rows, same order, as active_records_for_location -- but carrying only
  # the keys the hierarchy builder reads, pulled out in the database.
  #
  # The builder walks ~4,100 location rows and reads about thirty keys off
  # each. Handing it whole payloads meant deserializing every row's full JSON,
  # import columns and all, to use a fraction of it; that single step was 95 ms
  # of the user form's build. Projecting first leaves the Ruby untouched -- the
  # struct answers to `id` and `data` exactly like the record did -- while the
  # rows arrive already narrowed.
  def location_catalogue_records(module_slug)
    @location_catalogue_records ||= {}
    @location_catalogue_records[module_slug] ||= begin
      model = ModuleMirror.model_for(module_slug)
      if model
        projection = LOCATION_PROJECTION_KEYS.map { |key| "#{model.connection.quote(key)}, data -> #{model.connection.quote(key)}" }
        scope = model.active.catalogue_order
        scope = scope.for_slug(module_slug) if scope.respond_to?(:for_slug)
        scope.pluck(:id, Arel.sql("jsonb_strip_nulls(jsonb_build_object(#{projection.join(', ')}))"))
          .map { |id, data| LocationRecord.new(id, data) }
      else
        # Slug not moved onto a table of its own yet.
        active_records_for_location(module_slug)
      end
    end
  end

  def location_row(record, values)
    row = { id: record.id.to_s }
    data = record.data
    # Keep imported names and codes available when a parent select stores either.
    LOCATION_ROW_KEYS.each do |key, symbol|
      value = data[key]
      row[symbol] = value.to_s.strip if value.present?
    end
    values.each { |key, value| row[key] = value.to_s.strip if value.present? }
    row
  end

  def refresh_current_user_session_if_needed
    stored_user = session[:app_user]
    return unless stored_user.present?
    return unless stored_user["id"].to_i == @user.id || stored_user["username"].to_s == @user.user_name.to_s

    refresh_app_user_session!(@user)
  end
end
