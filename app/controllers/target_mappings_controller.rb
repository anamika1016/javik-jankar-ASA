require "net/http"
require "uri"
require "timeout"

class TargetMappingsController < ApplicationController
  before_action :block_vrp_target_write, only: [:create, :destroy]

  helper_method :target_type_label_for, :target_to_name_for

  TRAINING_TARGET_FIELDS = {
    "opg_training" => "OPG Training",
    "week_wise_opg" => "General Training/Meeting",
    "input_demo_inm" => "Input Demo INM",
    "input_demo_pm" => "Input Demo PM",
    "ffs" => "FFS"
  }.freeze

  EXTERNAL_VRP_USERS_CACHE_KEY = "asa-external-vrp-users-list".freeze
  EXTERNAL_VRP_USERS_STALE_CACHE_KEY = "asa-external-vrp-users-list-stale".freeze
  EXTERNAL_VRP_USERS_UNAVAILABLE_CACHE_KEY = "asa-external-vrp-users-list-unavailable".freeze

  def index
    @list_only_view = params[:list_only].to_s == "true"
    @vrp_target_view = non_admin_vrp_login?
    @admin_mapping_actions = admin_login? && !@list_only_view
    @remove_mapping_actions = !admin_login? && !non_admin_vrp_login? && !@list_only_view
    # Recent/JJ lists render no entry form. Avoid building its global location
    # and activity dropdowns for these read-only pages.
    unless @vrp_target_view || @list_only_view
      @vrps = target_vrps
      @month_options = module_options("month-master", "month_name")
      @main_activity_options = module_options("add-activity-group", "main_activity_name", "activity_group_name")
      @main_activity_type_map = main_activity_type_map
      @target_sub_activity_map = target_sub_activity_map
      # Entry opens in ICS mode. The existing vrp_mappings request loads the
      # authoritative Office List and selected FCO's blocks on a mode change;
      # do not fetch every office/block merely to render the unused JSON here.
      @block_fco_options = []
      @block_options_by_fco = {}
    end
    @target_mappings = dashboard_filtered_target_mappings(visible_target_mappings)
      .preload(:vrp_ics_mapping).order(updated_at: :desc).to_a
    ActiveRecord::Associations::Preloader.new(
      records: @target_mappings, associations: :vrp, scope: Vrp.without_agreement_signature
    ).call
    # The table is deliberately rendered from row hashes (it also supports
    # summary rows).  Build the normal record rows here; previously this was
    # never assigned, so a successfully saved mapping always looked empty.
    @target_mapping_rows = target_mapping_rows(@target_mappings)
    @target_farmers_by_id = {}
    unless @vrp_target_view || @list_only_view
      @edit_target = visible_target_mappings.find_by(id: params[:edit_id]) if params[:edit_id].present? && (@admin_mapping_actions || @remove_mapping_actions)
      @edit_payload = edit_payload(@edit_target)
      @sub_activity_options = target_sub_activity_options(@edit_payload[:main_activity_names], @edit_payload[:activity_names])
    end

    respond_to do |format|
      format.html
      format.xlsx { send_target_mappings_xlsx }
    end
  end

  def create
    if (deadline_error = target_deadline_error)
      redirect_to target_mappings_path, alert: deadline_error
      return
    end
    if (opg_error = training_target_opg_error)
      redirect_to target_mappings_path, alert: opg_error
      return
    end
    if (plan_error = weekly_plan_error)
      redirect_to target_mappings_path, alert: plan_error
      return
    end

    if editable_target
      batch_records = target_batch_records(editable_target)
      combinations = target_activity_combinations

      if combinations.blank?
        redirect_to target_mappings_path, alert: training_target_mode_error_message
        return
      end

      target_mappings = combinations.each_with_index.map do |(main_activity, sub_activity), index|
        target_mapping = batch_records[index] || TargetMapping.new
        plan = weekly_plan_for(main_activity, sub_activity)
        target_mapping.assign_attributes(single_target_mapping_attributes.merge(
          main_activity_name: main_activity,
          activity_name: sub_activity,
          target_quantity: plan&.fetch("monthly", nil).presence || single_target_mapping_attributes[:target_quantity]
        ).merge(weekly_target_attributes(plan)))
        target_mapping.vrp_ics_mapping_id = nil
        normalize_location_values(target_mapping)
        assign_afl_location_names(target_mapping)
        assign_creator(target_mapping) if target_mapping.new_record?
        target_mapping
      end

      unselected_records = batch_records[combinations.size..] || []

      errors = target_mappings.flat_map do |target_mapping|
        valid_mapping = target_vrp_allowed?(target_mapping) && assign_target_farmers(target_mapping) && target_mapping.valid?
        valid_mapping ? [] : target_mapping.errors.full_messages
      end

      if errors.blank?
        TargetMapping.transaction do
          unselected_records.each(&:destroy)
          target_mappings.each(&:save!)
          # save! skips records whose attributes did not change, leaving their
          # updated_at behind. The submission would then split into separate
          # rows, and the next edit would miss those records and add duplicates.
          # Put the whole submission on one timestamp.
          TargetMapping.where(id: target_mappings.map(&:id)).touch_all
        end
        redirect_to target_mappings_path, notice: "Target mapping updated successfully."
      else
        redirect_to target_mappings_path, alert: errors.uniq.to_sentence
      end
      return
    end

    mappings = build_target_mappings_for_selected_activities

    errors = mappings.flat_map do |target_mapping|
      valid_mapping = target_vrp_allowed?(target_mapping) && assign_target_farmers(target_mapping) && target_mapping.valid?
      valid_mapping ? [] : target_mapping.errors.full_messages
    end

    if mappings.any? && errors.blank?
      TargetMapping.transaction { mappings.each(&:save!) }
      redirect_to target_mappings_path, notice: "#{mappings.size} target mapping(s) saved successfully."
    else
      redirect_to target_mappings_path, alert: errors.presence&.to_sentence || training_target_mode_error_message
    end
  end

  def destroy
    visible_target_mappings.find(params[:id]).destroy
    redirect_to target_mappings_path, status: :see_other, notice: admin_login? ? "Target mapping deleted successfully." : "Target mapping removed successfully."
  end

  def jj_mapped_farmers
    user_mobile = current_app_user&.dig("mobile_no").to_s.strip.presence || current_app_user&.dig("username").to_s.strip
    user_record_type = current_app_user&.dig("record_type").to_s
    user_type = current_app_user&.dig("user_type").to_s
    is_admin = jj_mapped_farmers_admin?
    staff_login = user_record_type.casecmp?("User") || user_record_type.casecmp?("ModuleRecord")
    known_vrp_login = user_record_type.casecmp?("Vrp") || user_type.casecmp?("vrp")
    vrp_in_db = Vrp.without_agreement_signature.find_by("mobile_no = ? OR user_name = ?", user_mobile, user_mobile) if defined?(Vrp) && Vrp.table_exists? && user_mobile.present?
    blank_selection = params[:mobile_no].to_s.strip.blank? && params[:vrp_mobile].to_s.strip.blank?
    local_staff_options = jj_mapped_farmer_name_options if !is_admin && staff_login && !known_vrp_login && blank_selection
    local_profile = !is_admin && (known_vrp_login || !staff_login) && vrp_in_db&.name.present?
    # These paths never display/use the organisation-wide catalogue: a known
    # JJ already has the first-priority saved name, or staff have their own
    # mapped picker and no selected report yet. Avoid a 15-second remote call
    # that cannot affect either page. Legacy identity/API fallbacks remain.
    catalogue_unused = local_profile || local_staff_options.present?
    # A blank admin report needs the remote list only for its picker, not for
    # authentication, scoping or report data. Let that frame load independently
    # instead of holding the entire navigation on an external HTTP request.
    @deferred_api_vrp_users = request.format.html? && is_admin && blank_selection && params[:load_users] != "1"
    @api_vrp_users = (@deferred_api_vrp_users || catalogue_unused) ? [] : ReadStageTrace.measure("external.jj_catalogue") { fetch_external_vrp_users }
    @month_options = [
      ["January (01)", "1"],
      ["February (02)", "2"],
      ["March (03)", "3"],
      ["April (04)", "4"],
      ["May (05)", "5"],
      ["June (06)", "6"],
      ["July (07)", "7"],
      ["August (08)", "8"],
      ["September (09)", "9"],
      ["October (10)", "10"],
      ["November (11)", "11"],
      ["December (12)", "12"]
    ]
    @year_options = (2024..2030).map(&:to_s)

    # Detect if logged in user is Admin vs Jeevika Jankar (VRP)
    api_vrp_match = @api_vrp_users.find { |u| u[:mobile_no] == user_mobile } if user_mobile.present?

    if is_admin
      @is_vrp_login = false
      @selected_mobile_no = params[:mobile_no].to_s.strip.presence || params[:vrp_mobile].to_s.strip
      match = @api_vrp_users.find { |u| u[:mobile_no] == @selected_mobile_no }
      @selected_jj_name = match ? match[:name] : @selected_mobile_no
    else
      # A staff login is never a Jeevika Jankar login, even when a Vrp record or
      # the external list happens to carry the same mobile number. Only fall back
      # to those lookups when the session does not say what it is.
      @is_vrp_login = user_record_type.casecmp?("Vrp") || user_type.casecmp?("vrp")
      @is_vrp_login ||= (vrp_in_db.present? || api_vrp_match.present?) unless staff_login

      if @is_vrp_login
        @selected_mobile_no = user_mobile.presence || vrp_in_db&.mobile_no.presence || api_vrp_match&.dig(:mobile_no)
        @selected_jj_name = vrp_in_db&.name.presence || api_vrp_match&.dig(:name).presence || current_app_user&.dig("name").presence || current_app_user&.dig("user_name").presence || @selected_mobile_no
      else
        @selected_mobile_no = params[:mobile_no].to_s.strip.presence || params[:vrp_mobile].to_s.strip
        match = @api_vrp_users.find { |u| u[:mobile_no] == @selected_mobile_no }
        @selected_jj_name = match ? match[:name] : @selected_mobile_no
      end
    end

    # Admin keeps the full external list. A staff login picks from the Jeevika
    # Jankars under them, so the dropdown is never the whole organisation.
    @jj_name_options = if is_admin || @is_vrp_login
      []
    else
      local_staff_options || jj_mapped_farmer_name_options
    end
    # With exactly one Jeevika Jankar there is nothing to choose, so load them.
    if !is_admin && !@is_vrp_login && @selected_mobile_no.blank? && @jj_name_options.one?
      @selected_mobile_no = @jj_name_options.first.last
      @selected_jj_name = @jj_name_options.first.first
    end

    @selected_month = params[:month].to_s.strip.presence || Time.current.month.to_s
    @selected_year = params[:year].to_s.strip.presence || Time.current.year.to_s
    @selected_village_id = params[:village_id].to_s.strip

    @farmers = []
    @all_farmers = []
    @mapped_villages = []
    @total_count = 0

    if @selected_mobile_no.present? && @selected_month.present? && @selected_year.present?
      api_data = fetch_external_mapped_farmers(
        mobile_no: @selected_mobile_no,
        month: @selected_month,
        year: @selected_year
      )
      @all_farmers = api_data[:farmers]
      @mapped_villages = api_data[:mapped_villages]

      if @selected_village_id.present?
        @farmers = @all_farmers.select { |f| f[:village_id].to_s == @selected_village_id || f[:village_name].to_s.casecmp?(@selected_village_id) }
      else
        @farmers = @all_farmers
      end
      @total_count = @farmers.size
    end

    respond_to do |format|
      format.html
      format.xlsx { send_jj_mapped_farmers_xlsx }
    end
  end

  def jj_user_options
    return head :forbidden unless jj_mapped_farmers_admin?

    @api_vrp_users = ReadStageTrace.measure("external.jj_catalogue") { fetch_external_vrp_users }
    render layout: false
  end

  def vrp_mappings
    block_wise = target_entry_mode_block_wise?
    village_value = target_village_param
    render json: {
      fco_options: block_wise ? filtered_office_fco_options : fco_options(params[:vrp_id]),
      block_options: block_wise ? office_block_options(params[:fco_id]) : [],
      ics_options: ics_options_for(params[:fco_id], params[:vrp_id]),
      village_options: block_wise ? office_village_options(params[:fco_id], params[:block_id]) : village_options_for(params[:fco_id], params[:ics_id], params[:vrp_id]),
      farmers: block_wise ? external_village_farmers_for(village_value) : target_farmers_for(
        vrp_id: params[:vrp_id],
        fco_id: params[:fco_id],
        ics_id: params[:ics_id],
        village_id: village_value,
        month_name: params[:month_name],
        main_activity_name: params[:main_activity_name],
        activity_name: params[:activity_name],
        edit_target: edit_target_for_json
      )
    }
  end

  def user_blocks
    render json: { options: user_block_options }
  end

  def village_farmers
    village_value = params[:village_id].presence || params[:village_ids]
    if params[:data_type].to_s == "short"
      count = external_village_farmer_count_for(village_value)
      if count.nil?
        render json: { error: "Farmer count unavailable" }, status: :service_unavailable
      else
        render json: { farmers: [], count: count }
      end
      return
    end

    farmers = external_village_farmers_for(village_value)
    render json: { farmers: farmers, count: farmers.size }
  end

  def saved_farmers
    ids = params[:target_mapping_ids].to_s.split(",").uniq
    targets = TargetMapping.where(id: ids)
    farmer_ids = targets.pluck(:afl_ids).flat_map { |values| normalized_afl_ids(values) }.uniq
    return render json: { farmers: [] } if farmer_ids.blank?

    numeric_ids = farmer_ids.select { |id| id.match?(/\A\d+\z/) }
    local_farmers = []
    if numeric_ids.any? && defined?(Afl) && Afl.table_exists?
      local_farmers = Afl.where(id: numeric_ids).order(:farmer_name, :id)
        .select(:id, :farmer_name, :father_name, :tracenet_no, :mobile_no, :village_name).as_json
    end

    found_ids = local_farmers.map { |f| f["id"].to_s }
    missing_ids = farmer_ids - found_ids

    if missing_ids.any?
      village_values = targets.pluck(:village_id).compact_blank.uniq
      external_farmers = village_values.flat_map { |v| external_village_farmers_for(v) }
      missing_farmers = external_farmers.select { |f| missing_ids.include?(f[:id].to_s) }
      local_farmers += missing_farmers
    end

    render json: { farmers: local_farmers }
  end

  private

  def jj_mapped_farmers_admin?
    user = current_app_user
    mobile = user&.dig("mobile_no").to_s.strip.presence || user&.dig("username").to_s.strip
    user.is_a?(Hash) && (user["user_type"].to_s.casecmp?("admin") ||
      user["role"].to_s.casecmp?("admin") || mobile.casecmp?("admin") ||
      (helpers.respond_to?(:admin_user?) && helpers.admin_user?))
  end

  def jj_mapped_farmer_name_options
    jj_mapped_farmer_vrps.filter_map do |vrp|
      mobile = vrp.mobile_no.to_s.strip
      next if mobile.blank?

      [[vrp.name.presence || vrp.user_name, mobile].compact_blank.join(" - "), mobile]
    end.uniq { |_label, mobile| mobile }.sort_by { |label, _mobile| label.to_s.downcase }
  end

  # The farmer API frequently omits the address block, so the village would show
  # as "-" even though the list was fetched for one specific village. Keep the
  # selected village label and use it whenever the API leaves the name blank.
  def blank_village_name?(value)
    text = value.to_s.strip
    text.blank? || text == "-" || text.match?(/\A(?:null|nil|undefined|n\/a)\z/i)
  end

  def external_village_farmers_for(village_value)
    village_pairs = parse_location_values(village_value)
    village_names_by_id = village_pairs.to_h { |id, label| [id.to_s, label.to_s.strip] }
    village_ids = village_pairs.map { |id, _label| id.to_s }.reject(&:blank?)
    return [] if village_ids.blank?

    village_ids.uniq.each_slice(6).flat_map do |batch|
      keys = batch.index_with { |id| ["asa-village-farmer-list", id] }
      cached = Rails.cache.read_multi(*keys.values)
      threads = batch.to_h do |village_id|
        [village_id, Thread.new do
          Rails.application.executor.wrap do
            cached.fetch(keys.fetch(village_id)) do
              fetch_external_farmers(data_type: "detail", type: "village", id_key: "village_id", id: village_id)
            end
          end
        end]
      end
      resolved = ActiveSupport::Dependencies.interlock.permit_concurrent_loads do
        threads.transform_values(&:value)
      end
      fresh = resolved.filter_map do |id, rows|
        [keys.fetch(id), rows] if !cached.key?(keys.fetch(id)) && !rows.nil?
      end.to_h
      Rails.cache.write_multi(fresh, expires_in: 1.minute) if fresh.any?
      resolved.flat_map do |village_id, rows|
        raise "Farmer list unavailable; please retry" if rows.nil?

        # Cache raw API rows; the selected village label is request-specific.
        fallback = village_names_by_id[village_id].presence
        next rows if fallback.blank?

        rows.map do |farmer|
          blank_village_name?(farmer[:village_name]) ? farmer.merge(village_name: fallback) : farmer
        end
      end
    end
      .uniq { |farmer| farmer[:id].to_s }
      .sort_by { |farmer| [farmer[:farmer_name].to_s.downcase, farmer[:id].to_s] }
  end

  def external_village_farmer_count_for(village_value)
    village_ids = parse_location_values(village_value).map(&:first).reject(&:blank?).uniq
    # Bound concurrency so large village selections do not create one thread per village.
    counts = village_ids.each_slice(6).flat_map do |batch|
      batch.map do |village_id|
        Thread.new do
          Rails.application.executor.wrap do
            Rails.cache.fetch(["asa-village-farmer-count", village_id], expires_in: 1.minute, skip_nil: true) do
              fetch_external_farmer_count(village_id)
            end
          end
        end
      end.then do |threads|
        ActiveSupport::Dependencies.interlock.permit_concurrent_loads { threads.map(&:value) }
      end
    end
    counts.any?(&:nil?) ? nil : counts.sum
  end

  def fetch_external_farmer_count(village_id)
    uri = URI("https://asa.ploughmanagro.com/api/farmers/get_farmers.json")
    uri.query = URI.encode_www_form(data_type: "short", type: "village", village_id: village_id)
    response = AsaApiClient.get(uri, open_timeout: 3, read_timeout: 6)
    return nil unless response.is_a?(Net::HTTPSuccess)

    payload = JSON.parse(response.body)
    return nil if payload["success"] == false

    Integer(payload.fetch("count"))
  rescue StandardError => error
    Rails.logger.warn("Unable to load ASA farmer count for #{village_id}: #{error.class} - #{error.message}")
    nil
  end

  def fetch_external_farmers(data_type:, type:, id_key:, id:)
    return [] if id.blank?

    uri = URI("https://asa.ploughmanagro.com/api/farmers/get_farmers.json")
    rows = []
    page = 1

    loop do
      uri.query = URI.encode_www_form(data_type: data_type, type: type, id_key => id, page: page, per_page: 500)
      response = AsaApiClient.get(uri, open_timeout: 4, read_timeout: 12)
      return nil unless response.is_a?(Net::HTTPSuccess)

      payload = JSON.parse(response.body)
      return nil if payload["success"] == false

      page_rows = Array(payload["data"])
      rows.concat(page_rows)
      total_count = Integer(payload["count"])
      break if page_rows.empty? || rows.size >= total_count

      page += 1
    end

    rows.filter_map.with_index do |row, index|
      farmer = row["farmer"].is_a?(Hash) ? row["farmer"] : row
      address = row["address"].is_a?(Hash) ? row["address"] : {}
      grouping = row["grouping"].is_a?(Hash) ? row["grouping"] : {}
      farmer_id = farmer["farmer_unique_id"].presence || farmer["id"].presence || "#{type}-#{id}-#{index + 1}"
      farmer_name = farmer["farmer_name"].to_s.strip
      next if farmer_name.blank?

      {
        id: farmer_id.to_s,
        farmer_name: farmer_name,
        father_name: farmer["father_husband_name"].presence || farmer["father_name"].presence || "-",
        tracenet_no: farmer["tracenet_id"].presence || farmer["tracenet_no"].presence || "-",
        mobile_no: farmer["mobile_no"].presence || "-",
        khasara_no: Array(row["lands"]).filter_map { |land| land["khasra_no"].presence || land["plot_no"].presence }.join(", ").presence || "-",
        village_name: address["village"].presence || grouping["village"].presence || "-",
        selected: false
      }
    end
  rescue StandardError => error
    Rails.logger.warn("Unable to load ASA #{type} farmers for #{id}: #{error.class} - #{error.message}")
    nil
  end

  def user_block_options
    uri = URI("http://144.76.19.201:3003/api/get_user_list")
    response = Net::HTTP.start(uri.hostname, uri.port, open_timeout: 3, read_timeout: 8) do |http|
      http.get(uri.request_uri)
    end
    return [] unless response.is_a?(Net::HTTPSuccess)

    payload = JSON.parse(response.body)
    Array(payload["result"]).flat_map { |user| Array(user["working_zones"]) }.filter_map do |zone|
      block_id = zone["block_id"].to_s.strip
      block_name = zone["block"].to_s.strip
      next if block_id.blank? || block_name.blank?

      { value: [block_id, block_name].join("||"), label: block_name }
    end.uniq { |option| [option[:value], option[:label].downcase] }.sort_by { |option| option[:label].downcase }
  rescue JSON::ParserError, SocketError, Errno::ECONNREFUSED, Net::OpenTimeout, Net::ReadTimeout
    []
  end

  def block_vrp_target_write
    return unless non_admin_vrp_login?

    redirect_to target_mappings_path, alert: "VRP target records are view only for VRP login."
  end

  def target_mapping_params
    params.require(:target_mapping).permit(
      :vrp_id,
      :fco_id,
      :ics_id,
      :village_id,
      :month_name,
      :completion_date,
      :main_activity_name,
      :activity_name,
      :target_quantity,
      :target_entry_mode,
      :target_type,
      :new_farmer_target_quantity,
      main_activity_names: [],
      activity_names: [],
      afl_ids: [],
      training_targets: TRAINING_TARGET_FIELDS.keys + ["cc"],
      weekly_plan: [
        :main_activity,
        :sub_activity,
        :monthly,
        :week_1,
        :week_2,
        :week_3,
        :week_4,
        { afl_ids: [] }
      ]
    )
  end

  def single_target_mapping_attributes
    attrs = target_mapping_params.except(
      :main_activity_names,
      :activity_names,
      :afl_ids,
      :target_entry_mode,
      :target_type,
      :new_farmer_target_quantity,
      :training_targets,
      :weekly_plan
    )
    attrs[:main_activity_name] = target_activity_values(target_mapping_params[:main_activity_names]).first || attrs[:main_activity_name]
    attrs[:activity_name] = target_activity_values(target_mapping_params[:activity_names]).first || attrs[:activity_name]
    attrs[:target_quantity] = new_farmer_target_quantity if new_farmer_target_mode?
    # Block Wise entries keep the block in ics_id/ics_name, so the row itself
    # cannot say which picker filled it. Record the choice; the dashboard's
    # ICS Wise / Block Wise / Both views read it.
    if TargetMapping.column_names.include?("target_entry_mode")
      attrs[:target_entry_mode] = TargetMapping.normalize_entry_mode(target_mapping_params[:target_entry_mode])
    end
    attrs.merge!(training_target_attributes)
    attrs
  end

  def build_target_mappings_for_selected_activities
    target_activity_combinations.map do |main_activity, sub_activity|
      plan = weekly_plan_for(main_activity, sub_activity)
      target_mapping = TargetMapping.new(single_target_mapping_attributes.merge(
        main_activity_name: main_activity,
        activity_name: sub_activity,
        target_quantity: plan&.fetch("monthly", nil).presence || single_target_mapping_attributes[:target_quantity]
      ).merge(weekly_target_attributes(plan)))
      target_mapping.vrp_ics_mapping_id = nil
      normalize_location_values(target_mapping)
      assign_afl_location_names(target_mapping)
      assign_creator(target_mapping)
      target_mapping
    end
  end

  def build_target_mappings_for_training_targets
    selected_training_main_activity_names.product(selected_training_targets).map do |main_activity, (activity_name, quantity)|
      target_mapping = TargetMapping.new(single_target_mapping_attributes.merge(
        main_activity_name: main_activity,
        activity_name: activity_name,
        target_quantity: quantity
      ))
      target_mapping.vrp_ics_mapping_id = nil
      normalize_location_values(target_mapping)
      assign_afl_location_names(target_mapping)
      assign_creator(target_mapping)
      target_mapping
    end
  end

  def selected_training_targets
    raw = target_mapping_params[:training_targets]
    return [] unless raw.respond_to?(:to_h)

    raw.to_h.filter_map do |key, value|
      activity_name = TRAINING_TARGET_FIELDS[key.to_s]
      next if activity_name.blank?

      quantity = value.to_s.strip
      next if quantity.blank?
      # Skip zero-value entries — entering 0 means "not applicable" for
      # that training type; no mapping row should be created.
      next if quantity == "0" || quantity == "0.0"

      [activity_name, quantity]
    end
  end

  def training_target_attributes
    submitted_targets = target_mapping_params[:training_targets]
    valid_columns = TargetMapping.column_names

    (TRAINING_TARGET_FIELDS.keys + ["cc"]).index_with do |key|
      submitted_targets.respond_to?(:[]) ? submitted_targets[key].to_s.strip.presence : nil
    end.transform_keys { |key| "#{key}_target" }.select { |col, _| valid_columns.include?(col) }
  end

  def weekly_plan_rows
    raw = target_mapping_params[:weekly_plan]
    rows = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h.values : Array(raw)
    fallback_main_activity = selected_main_activity_names.join(", ")
    fallback_sub_activity = selected_sub_activity_names.join(", ")

    rows.filter_map do |row|
      values = row.respond_to?(:to_h) ? row.to_h.stringify_keys : {}
      next if values["main_activity"].blank?

      values["main_activity"] = fallback_main_activity if common_activity_token?(values["main_activity"]) && fallback_main_activity.present?
      values["sub_activity"] = fallback_sub_activity if common_activity_token?(values["sub_activity"]) && fallback_sub_activity.present?
      values
    end
  end

  def weekly_plan_for(main_activity, sub_activity)
    exact_plan = weekly_plan_rows.find do |row|
      row_main_activities = target_activity_values(row["main_activity"])
      row_sub_activities = target_activity_values(row["sub_activity"])
      main_match = row_main_activities.any? { |value| value.casecmp(main_activity.to_s.strip).zero? }
      sub_match = row_sub_activities.blank? || row_sub_activities.any? { |value| value.casecmp(sub_activity.to_s.strip).zero? }

      main_match && sub_match
    end
    return exact_plan if exact_plan

    weekly_plan_rows.find do |row|
      common_activity_token?(row["main_activity"]) ||
        row["main_activity"].to_s.include?(",") ||
        row["sub_activity"].to_s.include?(",")
    end
  end

  def apply_weekly_plan_target(target_mapping)
    training_target = selected_training_targets.find do |activity_name, _quantity|
      activity_name.to_s.casecmp(target_mapping.activity_name.to_s).zero?
    end
    if training_target
      target_mapping.target_quantity = training_target.last
      return
    end

    plan = weekly_plan_for(target_mapping.main_activity_name, target_mapping.activity_name)
    target_mapping.target_quantity = plan["monthly"] if plan&.dig("monthly").present?
    target_mapping.assign_attributes(weekly_target_attributes(plan)) if plan
  end

  def weekly_target_attributes(plan)
    return {} unless plan

    {
      week_1_target: integer_plan_value(plan["week_1"]),
      week_2_target: integer_plan_value(plan["week_2"]),
      week_3_target: integer_plan_value(plan["week_3"]),
      week_4_target: integer_plan_value(plan["week_4"])
    }
  end

  OPG_BREAKDOWN_KEYS = %w[week_wise_opg input_demo_inm input_demo_pm ffs].freeze

  def weekly_plan_error
    # New Farmer Target is not activity based.  It deliberately has no weekly
    # plan, Main Activity, or Sub Activity.
    return nil if new_farmer_target_mode?

    weekly_plan_rows.each do |row|
      monthly = integer_plan_value(row["monthly"])
      weeks = %w[week_1 week_2 week_3 week_4].map { |field| integer_plan_value(row[field]) }
      activity = [row["main_activity"], row["sub_activity"]].compact_blank.join(" - ")

      return "#{activity}: Monthly target must be greater than 0." unless monthly&.positive?
      return "#{activity}: Week targets must be whole numbers." if weeks.any?(&:nil?)
      return "#{activity}: Week 1 to Week 4 total must equal Monthly target (#{monthly})." unless weeks.sum == monthly
    end

    nil
  end

  def integer_plan_value(value)
    number = BigDecimal(value.to_s)
    return unless number >= 0 && number == number.to_i

    number.to_i
  rescue ArgumentError
    nil
  end

  def selected_main_activity_names
    target_activity_values(
      target_mapping_params[:main_activity_names].presence || target_mapping_params[:main_activity_name]
    )
  end

  def selected_sub_activity_names
    target_activity_values(
      target_mapping_params[:activity_names].presence || target_mapping_params[:activity_name]
    )
  end

  def common_activity_token?(value)
    value.to_s.strip.gsub("_", "").casecmp("common").zero?
  end

  def training_target_mode?
    selected_training_main_activity_names.any?
  end

  def selected_training_main_activity_names
    selected_main_activity_names.select { |name| training_main_activity_type?(main_activity_type_for(name)) }
  end

  def training_box_activity?(activity_name)
    TRAINING_TARGET_FIELDS.value?(activity_name.to_s)
  end

  def training_main_activity_type?(value)
    value.to_s.strip.casecmp("Training").zero?
  end

  def training_target_mode_error_message
    if training_target_mode?
      "Please enter at least one Training target (OPG Training, General Training/Meeting, Input Demo INM, Input Demo PM, or FFS)."
    else
      "Please select at least one Main Activity and Sub Activity."
    end
  end

  def target_activity_combinations
    if new_farmer_target_mode?
      selected = selected_target_activity_combinations
      return selected if selected.any?
      return [] if selected_main_activity_names.any? || selected_sub_activity_names.any?

      return [["New Farmer Target", "New Farmer Target"]]
    end

    selected_combinations = selected_target_activity_combinations
    return selected_combinations if selected_combinations.any?

    planned_combinations = weekly_plan_rows.map do |row|
      [row["main_activity"].to_s.strip, row["sub_activity"].to_s.strip.presence || row["main_activity"].to_s.strip]
    end.reject { |main_activity, sub_activity| main_activity.blank? || sub_activity.blank? }.uniq
    return planned_combinations if planned_combinations.any?

    []
  end

  def selected_target_activity_combinations
    main_activities = target_activity_values(target_mapping_params[:main_activity_names].presence || target_mapping_params[:main_activity_name])
    sub_activities = selected_sub_activity_names
    return [] if main_activities.blank? || sub_activities.blank?

    mapped_pairs = target_sub_activity_map.map do |row|
      [row[:main_activity].to_s.strip, row[:sub_activity].to_s.strip]
    end

    main_activities.product(sub_activities).select do |main_activity, sub_activity|
      mapped_pairs.blank? || mapped_pairs.any? do |mapped_main, mapped_sub|
        mapped_main.casecmp(main_activity).zero? && mapped_sub.casecmp(sub_activity).zero?
      end
    end.uniq
  end

  def target_activity_values(value)
    case value
    when Array
      value.flat_map { |item| target_activity_values(item) }
    when String
      stripped = value.strip
      return [] if stripped.blank?

      if stripped.start_with?("[")
        parsed = JSON.parse(stripped)
        return target_activity_values(parsed)
      end

      [stripped]
    else
      Array(value).flat_map { |item| target_activity_values(item) }
    end.map(&:to_s).map(&:strip).reject { |v| v.blank? || v == "__common__" }.uniq
  rescue JSON::ParserError
    [value.to_s.strip].reject { |v| v.blank? || v == "__common__" }
  end

  def target_village_param
    params[:village_ids].presence || params[:village_id]
  end

  # A month's targets close after its deadline day (Target Mapping Deadline
  # page). A saved target kept on its own month can still be edited.
  def target_deadline_error
    month_name = params.dig(:target_mapping, :month_name).to_s.strip
    return if month_name.blank?
    return if editable_target&.month_name.to_s.strip.casecmp?(month_name)

    completion_date = Date.iso8601(params.dig(:target_mapping, :completion_date).to_s) rescue nil
    TargetMappingDeadline.error_message(month_name, completion_date: completion_date)
  end

  def editable_target
    return if params.dig(:target_mapping, :id).blank?

    visible_target_mappings.find(params.dig(:target_mapping, :id))
  end

  def target_vrps
    return Vrp.without_agreement_signature.where(id: current_app_user["id"]).order(:name, :id) if non_admin_vrp_login?

    scope = Vrp.without_agreement_signature
    scope = scope.where(status: 55) if Vrp.column_names.include?("status")
    scope = scope.where(is_active: true) if Vrp.column_names.include?("is_active")
    unless cc_target_manager?
      scope = scope.merge(own_registered_vrps) unless admin_login?
      return scope.order(:name, :id)
    end

    # A CC's target scope is the complete mapped cluster, not only JJ records
    # registered by the CC personally.

    # Access-control can identify the same role as CC, Cluster Coordinator, or
    # Cluster Incharge. The mapped JJ rows are name-based, so keep this small
    # scoped collection in the same shape as the normal ActiveRecord result.
    labels = jj_mapped_cluster_labels
    return scope.order(:name, :id) if labels.blank?

    scope.where.not(cluster_incharge: [nil, ""]).select do |vrp|
      labels.include?(jj_mapped_person_key(vrp.cluster_incharge))
    end.sort_by { |vrp| [vrp.name.to_s.downcase, vrp.id.to_i] }
  end

  def target_vrp_allowed?(target_mapping)
    allowed = target_vrps
    allowed = if allowed.is_a?(Array)
      allowed.any? { |vrp| vrp.id.to_i == target_mapping.vrp_id.to_i }
    else
      allowed.where(id: target_mapping.vrp_id).exists?
    end
    return true if allowed

    target_mapping.errors.add(:vrp_id, "is not registered by you")
    false
  end

  # Which Jeevika Jankars sit under the signed-in staff member:
  #   Cluster Incharge          -> the ones mapped to them by name
  #   anyone posted to an office -> that office's (Agronomist, FCO, ...)
  #   otherwise                  -> the ones they registered or were handed
  def jj_mapped_farmer_vrps
    scope = Vrp.without_agreement_signature
    scope = scope.where(status: 55) if Vrp.column_names.include?("status")
    scope = scope.where(is_active: true) if Vrp.column_names.include?("is_active")

    cluster_labels = jj_mapped_cluster_labels
    if cluster_labels.any?
      return scope.where.not(cluster_incharge: [nil, ""]).select do |vrp|
        cluster_labels.include?(jj_mapped_person_key(vrp.cluster_incharge))
      end
    end

    office_keys = jj_mapped_office_keys
    if office_keys.any?
      return scope.where.not(fcoc: [nil, ""]).select do |vrp|
        office_keys.include?(AgreementVrpScope.office_key(vrp.fcoc))
      end
    end

    scope.merge(own_registered_vrps).to_a
  end

  # A saved cluster name often carries the role in brackets.
  def jj_mapped_person_key(value)
    value.to_s.sub(/\s*\([^)]*\)\s*\z/, "").gsub(/\s+/, " ").strip.downcase
  end

  def jj_mapped_cluster_labels
    roles = [
      current_app_user&.dig("role"), current_app_user&.dig("role_name"),
      current_app_user&.dig("stakeholder_role"), current_app_user&.dig("user_management_role")
    ].compact_blank.join(" ").downcase
    return [] unless cc_target_manager?

    [current_app_user&.dig("name"), current_app_user&.dig("username")]
      .compact_blank.map { |value| jj_mapped_person_key(value) }.uniq
  end

  def cc_target_manager?
    role_values = [
      current_app_user&.dig("role"), current_app_user&.dig("role_name"),
      current_app_user&.dig("stakeholder_role"), current_app_user&.dig("user_management_role"),
      current_app_user&.dig("person_type")
    ].compact_blank.join(" ").downcase

    role_values.match?(/\bcc\b/) || role_values.include?("cluster coordinator") ||
      role_values.include?("cluster incharge") || role_values.include?("cluster-incharge")
  end

  def jj_mapped_office_keys
    [
      current_app_user&.dig("fcoc"), current_app_user&.dig("fcoc_name"),
      current_app_user&.dig("office_name"), current_app_user&.dig("office"),
      current_app_user&.dig("parent_office")
    ].compact_blank.filter_map { |value| AgreementVrpScope.office_key(value).presence }.uniq
  end

  def own_registered_vrps
    ids = current_app_user_ids
    transferred_ids = transferred_vrp_ids
    return Vrp.where(id: transferred_ids) if ids.blank?

    scope = Vrp.none
    if ids.any?
      scope = scope.or(Vrp.where(created_by_id: ids))
      scope = scope.or(Vrp.where(user_id: ids)) if Vrp.column_names.include?("user_id")
    end
    # Jeevika Jankars handed over through the transfer form are worked on here
    # too, so they join the user's own registrations rather than replacing them.
    scope = scope.where.not(id: target_mapping_transfer_recipients.keys)
    scope = scope.or(Vrp.where(id: transferred_ids)) if transferred_ids.any?

    scope
  end

  # Ids transferred to the signed-in user for the Target Mapping screen.
  def transferred_vrp_ids
    return @transferred_vrp_ids if defined?(@transferred_vrp_ids)
    return @transferred_vrp_ids = [] unless defined?(ModuleRecord) && ModuleEntry.table_exists?

    labels = [
      current_app_user&.dig("name"),
      current_app_user&.dig("username"),
      current_app_user&.dig("user_name")
    ].compact_blank.map { |label| normalize_transfer_label(label) }
    return @transferred_vrp_ids = [] if labels.blank?

    @transferred_vrp_ids = target_mapping_transfer_recipients.select do |_id, recipient|
      labels.include?(normalize_transfer_label(recipient))
    end.keys
  end

  # The latest active handover owns access; original registration stays intact.
  def target_mapping_transfer_recipients
    return @target_mapping_transfer_recipients if defined?(@target_mapping_transfer_recipients)
    return @target_mapping_transfer_recipients = {} unless defined?(ModuleRecord) && ModuleEntry.table_exists?

    @target_mapping_transfer_recipients = (ModuleMirror.relation_for("jeevika-jankar-transfer") || ModuleEntry.where(module_slug: "jeevika-jankar-transfer"))
      .order(updated_at: :desc, id: :desc).each_with_object({}) do |record, recipients|
        next unless transfer_record_active?(record)
        next unless ["target mapping", "target mapping master"].include?(record.data["sidebar_menu"].to_s.strip.downcase)
        next if record.data["user_name"].blank?

        Array(record.data["jeevika_jankar_names"]).each do |label|
          id = label.to_s[/-\s*(\d+)\s*\z/, 1]
          recipients[id] ||= record.data["user_name"] if id
        end
      end
  end

  def transfer_record_active?(record)
    %w[deleted is_deleted discarded].none? { |flag| %w[1 true yes deleted].include?(record.data[flag].to_s.strip.downcase) } &&
      (record.data["status"].to_s.strip.blank? || record.data["status"].to_s.strip.casecmp("Active").zero?)
  end

  def normalize_transfer_label(value)
    value.to_s.sub(/\s*\([^)]*\)\s*\z/, "").gsub(/[^a-z0-9]+/i, " ").squish.downcase
  end

  def assign_afl_location_names(target_mapping)
    afl = afl_scope_for_location(
      target_mapping.fco_id,
      target_mapping.ics_id,
      target_mapping.village_id,
      target_mapping.fco_name,
      target_mapping.ics_name,
      target_mapping.village_name
    ).first

    target_mapping.fco_name = target_mapping.fco_name.presence || afl&.fco
    target_mapping.ics_name = target_mapping.ics_name.presence || afl&.ics_name
    target_mapping.village_name = target_mapping.village_name.presence || afl&.village_name
  end

  def assign_target_farmers(target_mapping)
    return assign_external_target_farmers(target_mapping) if target_entry_mode_block_wise?

    mapped_farmer_ids = afl_ids_for_location(
      target_mapping.fco_id,
      target_mapping.ics_id,
      target_mapping.village_id,
      target_mapping.fco_name,
      target_mapping.ics_name,
      target_mapping.village_name,
      vrp_id: target_mapping.vrp_id
    )
    plan = weekly_plan_for(target_mapping.main_activity_name, target_mapping.activity_name)
    selected_ids = normalized_afl_ids(plan ? plan["afl_ids"] : target_mapping_params[:afl_ids])
    selected_ids = submitted_farmer_ids if selected_ids.blank? && submitted_farmer_ids.present?
    if selected_ids.present? && target_mapping.target_quantity.to_i <= 0
      target_mapping.target_quantity = selected_ids.size
    end
    target_count = target_farmer_count(target_mapping)
    return false unless target_count

    target_mapping.afl_ids = selected_ids if plan
    if training_box_activity?(target_mapping.activity_name) || new_farmer_target_mode? || village_target_mode?
      if target_count <= 0
        target_mapping.errors.add(training_box_activity?(target_mapping.activity_name) ? :activity_name : :target_quantity, "target must be greater than 0")
        return false
      end

      target_mapping.afl_ids = []
      target_mapping.farmer_count = 0
      return true
    end

    if selected_ids.blank?
      target_mapping.errors.add(:afl_ids, "select at least one farmer")
      return false
    end

    if target_count != selected_ids.size
      target_mapping.errors.add(:target_quantity, "must match selected farmers count")
      return false
    end

    if selected_ids.size > mapped_farmer_ids.size && mapped_farmer_ids.any?
      target_mapping.errors.add(:target_quantity, "cannot be greater than registered farmers")
      return false
    end

    invalid_ids = selected_ids - mapped_farmer_ids
    if invalid_ids.any?
      target_mapping.errors.add(:afl_ids, "include farmers outside selected villages")
      return false
    end

    already_selected_ids = normalized_afl_ids(target_mapping.afl_ids)
    blocked_ids = (selected_ids - already_selected_ids) & assigned_farmer_ids_for(target_mapping)
    if blocked_ids.any?
      target_mapping.errors.add(:afl_ids, "#{blocked_ids.size} farmer already assigned for this activity")
      return false
    end

    target_mapping.afl_ids = selected_ids
    target_mapping.farmer_count = selected_ids.size
    true
  end

  def assign_external_target_farmers(target_mapping)
    plan = weekly_plan_for(target_mapping.main_activity_name, target_mapping.activity_name)
    selected_ids = normalized_afl_ids(plan ? plan["afl_ids"] : target_mapping_params[:afl_ids])
    selected_ids = submitted_farmer_ids if selected_ids.blank? && submitted_farmer_ids.present?
    if selected_ids.present? && target_mapping.target_quantity.to_i <= 0
      target_mapping.target_quantity = selected_ids.size
    end
    target_count = target_farmer_count(target_mapping)
    return false unless target_count

    target_mapping.afl_ids = selected_ids if plan
    if training_box_activity?(target_mapping.activity_name) || new_farmer_target_mode? || village_target_mode?
      if target_count <= 0
        target_mapping.errors.add(training_box_activity?(target_mapping.activity_name) ? :activity_name : :target_quantity, "target must be greater than 0")
        return false
      end

      target_mapping.afl_ids = []
      target_mapping.farmer_count = 0
      return true
    end

    if selected_ids.blank?
      target_mapping.errors.add(:afl_ids, "select at least one farmer")
      return false
    end

    if target_count != selected_ids.size
      target_mapping.errors.add(:target_quantity, "must match selected farmers count")
      return false
    end

    target_mapping.afl_ids = selected_ids
    target_mapping.farmer_count = selected_ids.size
    true
  end

  def target_farmer_count(target_mapping)
    quantity = BigDecimal(target_mapping.target_quantity.to_s)
    if quantity < 0 || quantity != quantity.to_i
      target_mapping.errors.add(:target_quantity, "must be a whole number of farmers")
      return nil
    end

    quantity.to_i
  rescue ArgumentError
    target_mapping.errors.add(:target_quantity, "is not a number")
    nil
  end

  def new_farmer_target_mode?
    new_farmer_target_quantity.present? && submitted_farmer_ids.blank?
  end

  def village_target_mode?
    target_mapping_params[:target_type].to_s.strip.downcase == "village"
  end

  def submitted_farmer_ids
    direct_ids = normalized_afl_ids(target_mapping_params[:afl_ids])
    planned_ids = weekly_plan_rows.flat_map { |row| normalized_afl_ids(row["afl_ids"]) }
    (direct_ids + planned_ids).uniq
  end

  def new_farmer_target_quantity
    target_mapping_params[:new_farmer_target_quantity].to_s.strip
  end

  # The location alone identifies the farmers, so the list loads as soon as FCO,
  # ICS and Village are chosen -- the same point at which Block Wise shows its
  # farmers. A Jeevika Jankar only narrows the list to its mapped AFLs when one
  # is picked; requiring it up front left ICS Wise showing nothing.
  def target_farmers_for(vrp_id:, fco_id:, ics_id:, village_id:, month_name:, main_activity_name:, activity_name:, edit_target: nil)
    return [] if fco_id.blank? || ics_id.blank? || village_id.blank?
    return [] unless defined?(Afl) && Afl.table_exists?

    assigned_ids = assigned_farmer_ids_for_location(
      vrp_id: vrp_id,
      fco_id: fco_id,
      ics_id: ics_id,
      village_id: village_id,
      month_name: month_name,
      main_activity_name: main_activity_name,
      activity_name: activity_name,
      edit_target: edit_target
    )
    selected_ids = normalized_afl_ids(edit_target&.afl_ids)

    parsed_fco_id, parsed_fco_name = parse_location_value(fco_id)
    parsed_ics_id, parsed_ics_name = parse_location_value(ics_id)
    parsed_village_values = parse_location_values(village_id)
    return [] if parsed_village_values.blank?

    # AFL rows do not always carry a village name, but the farmers were looked
    # up per village, so fall back to the selected village's own label.
    village_names_by_id = parsed_village_values.to_h { |id, label| [id.to_s, label.to_s.strip] }

    target_afl_scope_for_location(
      vrp_id,
      parsed_fco_id,
      parsed_ics_id,
      parsed_village_values.map(&:first),
      parsed_fco_name,
      parsed_ics_name,
      parsed_village_values.map(&:last)
    )
      .to_a
      .then do |afls|
        profiles_by_id = target_farmer_profiles_by_id(afls)

        afls.map do |afl|
          profile = profiles_by_id[afl.id.to_s] || {}
          {
            id: afl.id.to_s,
            farmer_name: profile[:farmer_name].presence || "Farmer ##{afl.id}",
            father_name: profile[:father_name].presence || "-",
            tracenet_no: profile[:tracenet_no].presence || "-",
            mobile_no: profile[:mobile_no].presence || "-",
            khasara_no: profile[:khasara_no].presence || "-",
            village_name: profile[:village_name].presence ||
              village_names_by_id[afl.village_id.to_s].presence || "-",
            assigned_to_other: assigned_ids.include?(afl.id.to_s),
            selected: selected_ids.include?(afl.id.to_s)
          }
        end.sort_by { |row| [row[:farmer_name].to_s.downcase, row[:id].to_s] }
      end
  end

  def assigned_farmer_ids_for(target_mapping)
    assigned_farmer_ids_for_location(
      vrp_id: target_mapping.vrp_id,
      fco_id: encoded_location_value(target_mapping.fco_id, target_mapping.fco_name),
      ics_id: encoded_location_value(target_mapping.ics_id, target_mapping.ics_name),
      village_id: target_mapping.village_id,
      month_name: target_mapping.month_name,
      main_activity_name: target_mapping.main_activity_name,
      activity_name: target_mapping.activity_name,
      edit_target: target_mapping
    )
  end

  def assigned_farmer_ids_for_location(vrp_id:, fco_id:, ics_id:, village_id:, month_name:, main_activity_name: nil, activity_name: nil, edit_target: nil)
    main_activity_names = target_activity_values(main_activity_name)
    activity_names = target_activity_values(activity_name)
    return [] if month_name.blank? || main_activity_names.blank? || activity_names.blank?

    scope = TargetMapping.all
    scope = scope.where("LOWER(TRIM(month_name)) = ?", month_name.to_s.strip.downcase)
    scope = scope.where("LOWER(TRIM(main_activity_name)) IN (?)", main_activity_names.map { |value| value.to_s.strip.downcase })
    scope = scope.where("LOWER(TRIM(activity_name)) IN (?)", activity_names.map { |value| value.to_s.strip.downcase })
    scope = scope.where.not(id: edit_target.id) if edit_target&.persisted?

    scope.pluck(:afl_ids).flat_map { |ids| normalized_afl_ids(ids) }.uniq
  end

  def afl_ids_for_location(fco_id, ics_id, village_id, fco_name = nil, ics_name = nil, village_name = nil, vrp_id: nil)
    return [] unless defined?(Afl) && Afl.table_exists?

    mapped_ids = mapped_afl_ids_for_location(
      vrp_id: vrp_id,
      fco_id: fco_id,
      ics_id: ics_id,
      village_id: village_id,
      fco_name: fco_name,
      ics_name: ics_name,
      village_name: village_name
    )
    return mapped_ids if mapped_ids.any?

    afl_scope_for_location(fco_id, ics_id, village_id, fco_name, ics_name, village_name).pluck(:id).map(&:to_s).uniq
  end

  def fco_options(vrp_id = nil)
    unique_fco_options(afl_fco_options + saved_location_options(vrp_id, :fco_id, :fco_name))
  end

  # Block-wise targets are assigned to offices, rather than to an AFL FCO.
  def filtered_office_fco_options
    all_options = office_fco_options
    return all_options if admin_login?

    fco_id = user_mapped_office_fco_id
    return all_options if fco_id.nil?

    matched = all_options.select { |opt| parse_location_value(opt[:value]).first == fco_id }
    matched.any? ? matched : all_options
  end

  def user_mapped_office_fco_id
    items = office_list_items
    return nil if items.blank?

    fco_ids = Set.new
    fco_by_id = {}
    items.each do |o|
      next unless o.dig("office_name", "name").to_s.strip.casecmp("fco").zero?
      fco_ids << o["id"].to_s
      fco_by_id[o["id"].to_s] = o
    end

    # The user's own office names their FCO, so it has to decide before the
    # block or district does. A block can sit under a different FCO in the
    # office list, and it used to win and point the form at that other FCO.
    keywords = [
      current_app_user["office_name"]&.gsub(/\AFCO[-\s]*C?\s*/i, ""),
      current_app_user["sub_office_name"]&.gsub(/\ATO\s*[-]\s*/i, ""),
      current_app_user["block"],
      current_app_user["district"]
    ].map { |v| v.to_s.strip.downcase }.reject(&:blank?).uniq

    return nil if keywords.blank?

    # Resolve one keyword completely before trying the next, so the highest
    # priority keyword decides instead of whichever office is listed first.
    # Within a keyword an exact name wins over a loose one: "FCO-Betul" has to
    # land on "Betul-FCO" and not on "ASA Betul", which merely contains it.
    keywords.each do |keyword|
      [true, false].each do |exact|
        fco_by_id.each do |id, fco|
          fco_name = fco["name"].to_s.strip.downcase
            .gsub(/[-\s]*(papl|fco)\s*\z/i, "").strip
          next if fco_name.blank?
          return id if exact ? fco_name == keyword : (fco_name.include?(keyword) || keyword.include?(fco_name))
        end

        items.each do |office|
          parent_id = office.dig("parent", "id").to_s
          next unless fco_ids.include?(parent_id)

          child_name = office["name"].to_s.strip.downcase
            .gsub(/[-\s]*(to|fpc|ics|fpo)\s*\z/i, "").strip
          next if child_name.blank?
          return parent_id if exact ? child_name == keyword : (child_name.include?(keyword) || keyword.include?(child_name))
        end
      end
    end

    nil
  end

  def office_fco_options
    api_options = office_list_fco_options
    return api_options if api_options.any?

    office_mapping_fco_options
  end

  def office_list_fco_options
    office_list_items.filter_map do |office|
      category = office.dig("office_name", "name").to_s.strip
      next unless category.casecmp("fco").zero?

      office_name = office["name"].to_s.strip
      next if office_name.blank?

      option_hash(office["id"].presence || office_name, office_name)
    end.then { |options| unique_fco_options(options).sort_by { |option| option[:label].to_s.downcase } }
  end

def office_block_options(fco_value)
  fco_id, fco_name = parse_location_value(fco_value)
  return [] if fco_id.blank? && fco_name.blank?

  blocks = OfficeTerritoryDirectory.blocks_for(office_list_items, fco_id, fco_name)
  # Office Setup already maps an FCO to its TOs. When the remote Office List is
  # temporarily unavailable, use that same saved mapping and the dedicated LG
  # Block master instead of showing a blank Block Wise form.
  blocks = saved_office_mapping_blocks(fco_id, fco_name) if blocks.blank?

  blocks
    .filter_map do |block|
      block_id = block["id"].presence || block["block_id"].presence
      block_name = office_location_name(block["name"]).presence || office_location_name(block["block_name"])
      next if block_name.blank?

      option_hash(block_id || block_name, block_name)
    end
    .then { |options| options.uniq { |option| parse_location_value(option[:value]).first.downcase }.sort_by { |option| option[:label].to_s.downcase } }
end

  def saved_office_mapping_blocks(fco_id, fco_name)
    fco_keys = [fco_id, fco_name].compact_blank.map { |value| office_mapping_key(value) }.reject(&:blank?).uniq
    return [] if fco_keys.blank? || !defined?(LgBlock) || !LgBlock.table_exists?

    to_names = office_mapping_records.filter_map do |record|
      office = first_present_data(record, "office_name", "office_category", "category_name").to_s
      next unless fco_keys.include?(office_mapping_key(office))

      first_present_data(record, "sub_office_name", "office_mapping", "office").to_s
        .sub(/\A\s*(?:to|fpc)\s*[-:]?\s*/i, "").strip.presence
    end.uniq
    return [] if to_names.blank?

    # Exact saved labels are preferred. The vowel-free comparison handles the
    # existing "Bongomunda" Office Setup spelling versus the LG master's
    # "Bangomunda", without inventing any new location data.
    normalized_names = to_names.index_by { |name| office_mapping_key(name) }
    compact_names = to_names.index_by { |name| office_mapping_key(name).delete("aeiou") }
    LgBlock.active.option_pairs.filter_map do |name, id|
      key = office_mapping_key(name)
      next unless normalized_names.key?(key) || compact_names.key?(key.delete("aeiou"))

      { "id" => id, "name" => { "en" => name } }
    end
  end

  def office_mapping_key(value)
    value.to_s.downcase
      .sub(/\A\s*fco(?:\s*[-:]?\s*c)?\s*[-:]?\s*/i, "")
      .sub(/\s*[-:]?\s*(?:fco|to|fpc)\s*\z/i, "")
      .gsub(/[^a-z0-9]/, "")
  end

  def office_village_options(_fco_value, block_value)
    fetch_external_villages(block_value)
  end

  def fetch_external_villages(block_value)
    block_id, = parse_location_value(block_value)
    return [] if block_id.blank?

    Rails.cache.fetch(["asa-vill-all-options", block_id], expires_in: 5.minutes, skip_nil: true) do
      uri = URI("https://asa.ploughmanagro.com/api/vill_all")
      uri.query = URI.encode_www_form(block_id: block_id)
      response = Net::HTTP.start(uri.hostname, uri.port, use_ssl: true, open_timeout: 4, read_timeout: 10) do |http|
        http.get(uri.request_uri)
      end
      return [] unless response.is_a?(Net::HTTPSuccess)

      payload = JSON.parse(response.body)
      return [] unless (payload["status"] == true || payload["status_code"] == 200) && payload["result"].is_a?(Array)

      options = payload["result"].filter_map do |v|
        vid = v["id"].to_s.strip
        vname = v["name"].to_s.strip
        next if vid.blank? || vname.blank?

        option_hash(vid, vname)
      end

      unique_location_options(options).sort_by { |option| option[:label].to_s.downcase }
    end
  rescue StandardError => error
    Rails.logger.warn("Unable to fetch vill_all for block #{block_value}: #{error.class} - #{error.message}")
    []
  end

  def office_descendant_ids(offices, fco_id, fco_name)
    selected_name = fco_name.presence || fco_id
    ids = offices.filter_map do |office|
      office_id = office["id"].to_s
      office_name = office["name"].to_s.strip
      office_id if office_id == fco_id || office_name.casecmp?(selected_name)
    end.uniq

    loop do
      child_ids = offices.filter_map do |office|
        office_id = office["id"].to_s
        office_id if office.dig("parent", "id").to_s.in?(ids) && !ids.include?(office_id)
      end
      break if child_ids.empty?

      ids.concat(child_ids)
    end
    ids
  end

  def office_list_items
    return @office_list_items if defined?(@office_list_items)

    # Use the one shared snapshot. This prevents Target Mapping and Office
    # List from independently waiting on the same remote Office API.
    @office_list_items = OfficeTerritoryDirectory.items
  end

  def office_location_name(value)
    value.is_a?(Hash) ? value["en"].presence || value["hn"].presence : value.to_s.strip
  end

  # Keep locally maintained Office Setup records as a fallback when the Office
  # List service is temporarily unavailable.
  def office_mapping_fco_options
    return [] unless defined?(ModuleRecord) && ModuleEntry.table_exists?

    office_mapping_records
      .filter_map do |record|
        office_name = first_present_data(record, "office_name", "office_category", "category_name").to_s.strip
        # Older Office Setup rows save the FCO name itself in office_name
        # (for example "FCO-C Turekela") rather than a separate category.
        next unless office_name.casecmp("fco").zero? || office_name.match?(/\Afco(?:\s*[-:]?\s*c)?\b/i)

        office_name = first_present_data(record, "sub_office_name", "office_mapping", "office").to_s.strip if office_name.casecmp("fco").zero?
        next if office_name.blank?

        option_hash(office_name, office_name)
      end
      .then { |options| unique_fco_options(options).sort_by { |option| option[:label].to_s.downcase } }
  end

  # Active Sub Office rows, newest first. Served from module_sub_offices when
  # it exists: the active filter and ordering happen in the database there,
  # where this previously loaded every row and filtered on status in Ruby.
  def office_mapping_records
    return ModuleMirror.records_for("office-mapping-add") if ModuleMirror.covers?("office-mapping-add")

    ModuleEntry.where(module_slug: "office-mapping-add")
      .order(created_at: :desc)
      .select { |record| record.data["status"].blank? || record.data["status"].to_s.casecmp("active").zero? }
  end

  def target_entry_mode_block_wise?
    params[:target_entry_mode].to_s == "block_wise" ||
      (params[:target_mapping].respond_to?(:[]) && params[:target_mapping][:target_entry_mode].to_s == "block_wise")
  end

  def ics_options_for(fco_value, vrp_id = nil)
    return [] if fco_value.blank?

    mapping_scope = filter_mapping_location(mapped_location_scope(vrp_id), :fco_id, :fco_name, fco_value)
    # A block-wise target saves its selected block in the legacy ics_id/ics_name
    # columns. Those target rows are not ICS choices and must never be mixed into
    # the ICS-wise dropdown. VrpIcsMapping remains as a valid historical ICS
    # source, alongside the AFL source of truth.
    saved_options = mapping_location_options(mapping_scope, :ics_id, :ics_name)

    unique_location_options(afl_ics_options_for(fco_value) + saved_options)
  end

  def village_options_for(fco_value, ics_value, vrp_id = nil)
    return [] if fco_value.blank? || ics_value.blank?

    mapping_scope = filter_mapping_location(mapped_location_scope(vrp_id), :fco_id, :fco_name, fco_value)
    mapping_scope = filter_mapping_location(mapping_scope, :ics_id, :ics_name, ics_value)
    target_scope = filter_mapping_location(target_location_scope(vrp_id), :fco_id, :fco_name, fco_value)
    target_scope = filter_mapping_location(target_scope, :ics_id, :ics_name, ics_value)
    saved_options = saved_location_options(vrp_id, :village_id, :village_name, mapping_scope, target_scope)

    unique_location_options(afl_village_options_for(fco_value, ics_value) + saved_options)
  end

  def afl_fco_options
    return [] unless defined?(Afl) && Afl.table_exists?

    Afl
      .where.not(fco_id: [nil, ""])
      .or(Afl.where.not(fco: [nil, ""]))
      .select(:fco_id, :fco)
      .distinct
      .order(:fco, :fco_id)
      .map { |afl| option_hash(afl.fco_id.presence || afl.fco, afl.fco) }
  end

  def afl_ics_options_for(fco_value)
    return [] if fco_value.blank? || !defined?(Afl) || !Afl.table_exists?

    fco_id, fco_name = parse_location_value(fco_value)
    scope = filter_afl_location(Afl.all, :fco_id, :fco, fco_id, fco_name)
    scope
      .where.not(ics_id: [nil, ""])
      .select(:ics_id, :ics_name)
      .distinct
      .order(:ics_name, :ics_id)
      .map { |afl| option_hash(afl.ics_id, afl.ics_name) }
  end

  def afl_village_options_for(fco_value, ics_value)
    return [] if fco_value.blank? || ics_value.blank? || !defined?(Afl) || !Afl.table_exists?

    fco_id, fco_name = parse_location_value(fco_value)
    ics_id, ics_name = parse_location_value(ics_value)
    scope = filter_afl_location(Afl.all, :fco_id, :fco, fco_id, fco_name)
    scope = filter_afl_location(scope, :ics_id, :ics_name, ics_id, ics_name)
    scope
      .where.not(village_id: [nil, ""])
      .select(:village_id, :village_name)
      .distinct
      .order(:village_name, :village_id)
      .map { |afl| option_hash(afl.village_id, afl.village_name) }
  end

  def mapped_location_scope(vrp_id = nil)
    scope = visible_vrp_ics_mappings
    scope = scope.where(vrp_id: vrp_id) if vrp_id.present?
    scope
  end

  def target_location_scope(vrp_id = nil)
    scope = visible_target_mappings
    scope = scope.where(vrp_id: vrp_id) if vrp_id.present?
    scope
  end

  def saved_location_options(vrp_id, id_column, name_column, mapping_scope = nil, target_scope = nil)
    mapping_scope ||= mapped_location_scope(vrp_id)
    target_scope ||= target_location_scope(vrp_id)

    unique_location_options(
      mapping_location_options(mapping_scope, id_column, name_column) +
      target_location_options(target_scope, id_column, name_column)
    )
  end

  def unique_location_options(options)
    Array(options).uniq { |option| [option[:value].to_s, option[:label].to_s] }
  end

  def unique_fco_options(options)
    Array(options).each_with_object({}) do |option, unique|
      fco_id, fco_name = parse_location_value(option[:value])
      fco_id = fco_id.to_s.strip
      fco_name = fco_name.to_s.strip
      fco_name = option[:label].to_s.strip if fco_name.blank?
      fco_name = fco_name.sub(/\s*-\s*#{Regexp.escape(fco_id)}\s*\z/i, "").strip if fco_id.present?

      next if fco_id.blank? || fco_name.blank?
      next if [fco_id, fco_name].any? { |value| value.casecmp("null").zero? }

      normalized = option_hash(fco_id, fco_name)
      key = normalized_fco_key(fco_name)
      current = unique[key]
      current_id, current_name = parse_location_value(current&.dig(:value))
      current_has_code = current.present? && current_id.present? && !current_id.casecmp(current_name.to_s).zero?
      candidate_has_code = !fco_id.casecmp(fco_name).zero?
      # Same office under two spellings ("Bhawanipatna" vs "Bhawanipatna - FCO"):
      # keep the shorter label so the suffixed duplicate does not win.
      candidate_is_cleaner = current.present? && current_has_code && candidate_has_code &&
        fco_name.length < current_name.to_s.length

      unique[key] = normalized if current.blank? ||
        (!current_has_code && candidate_has_code) ||
        candidate_is_cleaner
    end.values
  end

  # The Office List API returns the same FCO both bare and with a trailing
  # "- FCO"/"PAPL" marker, which used to key as two separate offices and list
  # the office twice.
  def normalized_fco_key(fco_name)
    stripped = fco_name.to_s.downcase.strip
      .sub(/[-\s]*(papl|fco(?:[-\s]*c)?)\s*\z/i, "")
      .strip

    stripped.presence || fco_name.to_s.downcase.strip
  end

  def mapping_location_options(scope, id_column, name_column)
    location_options(scope, id_column, name_column)
  end

  def target_location_options(scope, id_column, name_column)
    location_options(scope, id_column, name_column)
  end

  def location_options(scope, id_column, name_column)
    return [] unless scope

    scope
      .where.not(id_column => [nil, ""])
      .reorder(name_column => :asc, id_column => :asc)
      .pluck(id_column, name_column)
      .uniq
      .map { |value, label| option_hash(value, label) }
  end

  def filter_mapping_location(scope, id_column, name_column, location_value)
    id, label = parse_location_value(location_value)
    return scope.none if id.blank?

    id_scope = scope.where(id_column => id)
    return id_scope if label.blank?

    label_scope = id_scope.where(name_column => label)
    label_scope.exists? ? label_scope : id_scope
  end

  def mapped_afl_ids_for_location(vrp_id:, fco_id:, ics_id:, village_id:, fco_name: nil, ics_name: nil, village_name: nil)
    return [] unless defined?(VrpIcsMapping) && VrpIcsMapping.table_exists?

    village_values = parse_location_values(village_id)
    village_ids = village_values.map(&:first).reject(&:blank?).uniq
    village_names = Array(village_name).flat_map { |value| label_value_list(value) }.presence ||
      village_values.map(&:last).reject(&:blank?).uniq
    return [] if fco_id.blank? || ics_id.blank? || village_ids.blank?

    scope = mapped_location_scope(vrp_id)
    scope = filter_mapping_location(scope, :fco_id, :fco_name, encoded_location_value(fco_id, fco_name))
    scope = filter_mapping_location(scope, :ics_id, :ics_name, encoded_location_value(ics_id, ics_name))
    scope.to_a
      .select do |mapping|
        mapped_village_ids = parse_location_values(mapping.village_id).map(&:first)
        mapped_village_names = label_value_list(mapping.village_name)
        (mapped_village_ids & village_ids).any? ||
          (village_names.present? && (mapped_village_names & village_names).any?)
      end
      .flat_map { |mapping| normalized_afl_ids(mapping.afl_ids) }
      .uniq
  end

  def target_afl_scope_for_location(vrp_id, fco_id, ics_id, village_id, fco_name = nil, ics_name = nil, village_name = nil)
    mapped_ids = mapped_afl_ids_for_location(
      vrp_id: vrp_id,
      fco_id: fco_id,
      ics_id: ics_id,
      village_id: village_id,
      fco_name: fco_name,
      ics_name: ics_name,
      village_name: village_name
    )
    if mapped_ids.any?
      mapped_scope = Afl.where(id: mapped_ids)
      return mapped_scope if mapped_scope.exists?
    end

    afl_scope_for_location(fco_id, ics_id, village_id, fco_name, ics_name, village_name)
  end

  def option_hash(value, label)
    text = label.present? && label.to_s == value.to_s ? label.to_s : [label.presence, value].compact.join(" - ")
    { value: encoded_location_value(value, label), label: text.presence || value.to_s }
  end

  def target_farmer_profiles_by_id(afls)
    afls = Array(afls)
    ids = afls.map { |afl| afl.id.to_s }.reject(&:blank?).uniq
    return {} if ids.blank?

    afls_by_id = afls.index_by { |afl| afl.id.to_s }
    ids.each_with_object({}) do |id, memo|
      afl = afls_by_id[id]
      # AFL already contains the fields shown in Target Mapping.  Resolving
      # every selected farmer again through name-based Farmer Information and
      # Exit Declaration searches created massive IN queries and delayed a
      # target submit by several seconds.  Use this one preloaded AFL batch.
      memo[id] = {
        id: id,
        farmer_name: target_farmer_text_value(afl&.farmer_name).presence || "Farmer ##{id}",
        father_name: target_farmer_text_value(afl&.father_name),
        tracenet_no: target_farmer_text_value(afl&.tracenet_no),
        mobile_no: target_farmer_text_value(afl&.mobile_no),
        khasara_no: target_farmer_text_value(afl&.khasara_no),
        village_name: target_farmer_text_value(afl&.village_name)
      }
    end
  end

  def target_farmer_text_value(value)
    value.to_s.strip.presence
  end

  def normalize_location_values(target_mapping)
    fco_id, fco_name = parse_location_value(target_mapping.fco_id)
    ics_id, ics_name = parse_location_value(target_mapping.ics_id)
    village_values = parse_location_values(target_mapping.village_id)
    village_ids = village_values.map(&:first).reject(&:blank?).uniq
    village_names = village_values.map(&:last).reject(&:blank?).uniq

    target_mapping.fco_id = fco_id
    target_mapping.fco_name = fco_name
    target_mapping.ics_id = ics_id
    target_mapping.ics_name = ics_name
    target_mapping.village_id = if village_ids.blank?
                                  nil
                                else
                                  village_ids.one? ? village_ids.first : village_ids.to_json
                                end
    target_mapping.village_name = village_names.join(", ").presence
  end

  def afl_scope_for_location(fco_id, ics_id, village_id, fco_name = nil, ics_name = nil, village_name = nil)
    village_ids = Array(village_id).flat_map { |value| parse_location_values(value).map(&:first) }.reject(&:blank?).uniq
    village_names = Array(village_name).flat_map { |value| label_value_list(value) }.map(&:to_s).reject(&:blank?).uniq

    scope = filter_afl_location(Afl.all, :fco_id, :fco, fco_id, fco_name)
    scope = filter_afl_location(scope, :ics_id, :ics_name, ics_id, ics_name)
    filter_afl_location(scope, :village_id, :village_name, village_ids, village_names)
  end

  def filter_afl_location(scope, id_column, name_column, id_value, name_value)
    id_values = Array(id_value).flat_map { |value| location_value_list(value).map { |item| parse_location_value(item).first } }.reject(&:blank?).uniq
    label_values = location_label_variants(name_value, id_values)
    # Office List uses labels such as "Bhawanipatna - FCO", while imported
    # AFL data can carry the same FCO as simply "Bhawanipatna". The suffix is
    # display metadata, not a different geographic scope.
    label_values.concat(fco_location_label_variants(label_values)) if name_column.to_sym == :fco
    label_values.uniq!
    return scope.none if id_values.blank? && label_values.blank?

    conditions = []
    bind_values = {}
    if id_values.any?
      conditions << "#{Afl.connection.quote_column_name(id_column)} IN (:ids)"
      bind_values[:ids] = id_values
    end
    if label_values.any?
      conditions << "LOWER(TRIM(#{Afl.connection.quote_column_name(name_column)})) IN (:labels)"
      bind_values[:labels] = label_values.map(&:downcase)
    end

    scope.where(conditions.join(" OR "), bind_values)
  end

  def location_label_variants(*values)
    Array(values).flatten.flat_map { |value| label_value_list(value) }
      .flat_map do |label|
        text = label.to_s.strip
        [text, text.sub(/\s+-\s*\d+\z/, "").strip]
      end
      .reject(&:blank?)
      .uniq
  end

  def fco_location_label_variants(values)
    Array(values).filter_map do |value|
      normalized = value.to_s.strip.sub(/\s*-\s*FCO(?:\s*-\s*\d+)?\s*\z/i, "").strip
      normalized.presence unless normalized.casecmp?(value.to_s.strip)
    end
  end

  def encoded_location_value(value, label)
    value = value.to_s
    label = label.to_s
    return value if label.blank?

    "#{value}||#{label}"
  end

  def parse_location_value(value)
    raw_value = value.to_s.strip
    id, label = raw_value.split("||", 2)
    if label.blank? && raw_value.match?(/\s-\s/)
      display_label, display_id = raw_value.rpartition(" - ").values_at(0, 2)
      if display_id.to_s.match?(/\A\d+\z/)
        id = display_id
        label = display_label
      end
    end

    [id.to_s.strip, label.to_s.strip.presence]
  end

  def parse_location_values(value)
    location_value_list(value)
      .map { |item| parse_location_value(item) }
      .reject { |id, _label| id.blank? }
      .uniq { |id, label| [id, label] }
  end

  def location_value_list(value)
    case value
    when Array
      value.flat_map { |item| location_value_list(item) }
    when String
      stripped = value.strip
      return [] if stripped.blank?

      if stripped.start_with?("[")
        parsed = JSON.parse(stripped)
        return location_value_list(parsed)
      end

      [stripped]
    else
      Array(value).flat_map { |item| location_value_list(item) }
    end
  rescue JSON::ParserError
    [value.to_s]
  end

  def village_ids_for(target_mapping)
    parse_location_values(target_mapping.village_id).map(&:first)
  end

  def label_value_list(value)
    location_value_list(value).flat_map { |item| item.to_s.split(",").map(&:strip) }
  end

  def normalized_afl_ids(ids)
    parsed_ids = ids.is_a?(String) ? JSON.parse(ids) : ids
    Array(parsed_ids).map(&:to_s).reject(&:blank?).uniq
  rescue JSON::ParserError
    []
  end

  def module_options(module_slug, *field_keys)
    return [] unless defined?(ModuleRecord) && ModuleEntry.table_exists?

    # These options only read the requested labels and status. Loading each
    # complete legacy JSON record also decodes unrelated uploads/metadata, then
    # filters status in Ruby. Keep the exact legacy rule (blank or capital-A
    # Active only), ordering and first-present-field precedence while asking
    # PostgreSQL for only the JSON keys this method can observe.
    return [] if field_keys.empty?
    projection = field_keys.map do |key|
      # Serialized record data has string keys; preserve missing symbol keys.
      key.is_a?(String) ? "data::jsonb -> #{ActiveRecord::Base.connection.quote(key)}" : "NULL"
    end.join(", ")

    ModuleEntry.where(module_slug: module_slug)
      .where("COALESCE(data::jsonb ->> 'status', '') IN ('', 'Active')")
      .order(created_at: :desc)
      .pluck(Arel.sql("jsonb_build_array(#{projection})"))
      .filter_map { |values| values.filter_map(&:presence).first }
      .uniq
  end

  def first_present_data(record, *keys)
    data = record.respond_to?(:data) ? record.data : record
    data ||= {}
    keys.filter_map { |key| data[key].presence }.first
  end

  def main_activity_type_map
    return [] unless defined?(ModuleRecord) && ModuleEntry.table_exists?
    return @main_activity_type_map if defined?(@main_activity_type_map)

    @main_activity_type_map = (ModuleMirror.relation_for("add-activity-group") || ModuleEntry.where(module_slug: "add-activity-group"))
      .order(created_at: :desc)
      .select { |record| record.data["status"].blank? || record.data["status"] == "Active" }
      .filter_map do |record|
        main_activity = first_present_data(record, "main_activity_name", "activity_group_name", "activity_group", "group_name").to_s.strip
        next if main_activity.blank?

        {
          main_activity: main_activity,
          main_activity_type: first_present_data(record, "main_activity_type").presence || "Training"
        }
      end
      .uniq { |row| row[:main_activity].to_s.downcase }
  end

  def target_sub_activity_map
    return [] unless defined?(ModuleRecord) && ModuleEntry.table_exists?
    return @target_sub_activity_map if defined?(@target_sub_activity_map)

    @target_sub_activity_map = (ModuleMirror.relation_for("add-vrp-activity") || ModuleEntry.where(module_slug: "add-vrp-activity"))
      .order(created_at: :desc)
      .select { |record| record.data["status"].blank? || record.data["status"] == "Active" }
      .filter_map do |record|
        main_activity = first_present_data(record, "main_activity", "activity_group", "activity_group_name", "main_activity_name").to_s.strip
        sub_activity = first_present_data(record, "sub_activity_name", "activity_name", "vrp_activity_name").to_s.strip
        next if main_activity.blank? || sub_activity.blank?

        { main_activity: main_activity, sub_activity: sub_activity }
      end
      .uniq
  end

  def target_sub_activity_options(main_activity, selected_sub_activities = [])
    selected_main_activities = target_activity_values(main_activity).map { |value| value.to_s.strip.downcase }
    return [] if selected_main_activities.blank?

    (
      target_sub_activity_map
      .select { |row| selected_main_activities.include?(row[:main_activity].to_s.strip.downcase) }
      .filter_map { |row| row[:sub_activity].presence }
      .uniq + target_activity_values(selected_sub_activities)
    ).uniq
  end

  def visible_target_mappings
    return TargetMapping.all if admin_login?
    return TargetMapping.where(vrp_id: current_app_user["id"]) if non_admin_vrp_login?

    if cc_target_manager?
      mapped_vrp_ids = Array(target_vrps).map(&:id)
      return TargetMapping.where(vrp_id: mapped_vrp_ids) if mapped_vrp_ids.any?
    end

    own = TargetMapping.where(created_by_type: current_app_user["record_type"], created_by_id: current_app_user["id"])
    own = own.where.not(vrp_id: target_mapping_transfer_recipients.keys)
    own.or(TargetMapping.where(vrp_id: transferred_vrp_ids))
  end

  def dashboard_filtered_target_mappings(scope)
    fco_ids = Array(params[:fco_id]).flatten.map(&:to_s).map(&:strip).reject(&:blank?).uniq
    fcoc = params[:fcoc].to_s.strip
    ics = params[:ics].to_s.strip
    month = params[:month].to_s.strip
    main_activity = params[:main_activity].to_s.strip
    sub_activity = params[:sub_activity].to_s.strip
    vrp_id = params[:vrp_id].to_s.strip

    scope = scope.where("LOWER(BTRIM(COALESCE(fco_id, ''))) IN (:fco_ids)", fco_ids: fco_ids.map(&:downcase)) if fco_ids.any?
    if fcoc.present?
      normalized_fcoc = fcoc.downcase
      short_fcoc = normalized_fcoc.sub(/\Afco\s*-\s*c\s+/, "").strip
      scope = scope.where(
        "LOWER(BTRIM(COALESCE(fco_name, ''))) IN (:fcocs) OR LOWER(BTRIM(COALESCE(fco_id, ''))) IN (:fcocs)",
        fcocs: [normalized_fcoc, short_fcoc].uniq
      )
    end
    if ics.present?
      scope = scope.where(
        "LOWER(BTRIM(COALESCE(ics_name, ''))) = :ics OR LOWER(BTRIM(COALESCE(ics_id, ''))) = :ics",
        ics: ics.downcase
      )
    end
    scope = scope.where("LOWER(BTRIM(month_name)) = ?", month.downcase) if month.present?
    scope = scope.where("LOWER(BTRIM(main_activity_name)) = ?", main_activity.downcase) if main_activity.present?
    scope = scope.where("LOWER(BTRIM(activity_name)) = ?", sub_activity.downcase) if sub_activity.present?
    scope = scope.where(vrp_id: vrp_id) if vrp_id.present?
    scope
  end

  # Picking several sub activities saves one record per sub activity.  The list
  # shows a submission back as a single row, so records saved together are
  # grouped here; sub activities mapped at another time stay on their own row.
  TARGET_BATCH_WINDOW = 10.seconds

  def target_mapping_rows(target_mappings)
    Array(target_mappings)
      .group_by { |target| target_batch_signature(target) }
      .flat_map { |_signature, records| target_submission_batches(records) }
      .sort_by { |batch| -batch.map { |target| target_batch_time(target) }.max.to_f }
      .map { |batch| target_mapping_row(batch) }
  end

  # Submitting a mapping saves every one of its sub activity records in the same
  # moment, and updating it re-saves them all again, so updated_at is what ties
  # a batch together — created_at differs once a sub activity is added later.
  def target_batch_time(target)
    target.updated_at || target.created_at || Time.zone.at(0)
  end

  def target_batch_signature(target)
    [
      target.vrp_id, target.fco_id, target.ics_id, target.village_id,
      target.month_name, target.completion_date,
      target.main_activity_name.to_s.strip.downcase
    ]
  end

  def target_submission_batches(records)
    records.sort_by { |target| target_batch_time(target) }.slice_when do |previous, current|
      target_batch_time(current) - target_batch_time(previous) > TARGET_BATCH_WINDOW
    end.to_a
  end

  def target_mapping_row(batch)
    primary = batch.first
    {
      target: primary,
      batch_ids: batch.map(&:id),
      main_activities: target_activity_values(primary.main_activity_name),
      sub_activities: batch.flat_map { |target| target_activity_values(target.activity_name) }.uniq,
      target_quantity: primary.target_quantity,
      weekly_values: primary.weekly_target_values,
      farmer_ids: batch.flat_map { |target| normalized_afl_ids(target.afl_ids) }.uniq
    }
  end

  # TO of a mapping's Jeevika Jankar (or of its FCO), shown after FCO.
  def target_to_name_for(target)
    (@target_to_names ||= JeevikaJankarToName.new).for(vrp_id: target.vrp_id, fco: target.fco_name)
  end

  def send_target_mappings_xlsx
    has_cc = TargetMapping.column_names.include?("cc_target")
    headers = [
      "Jeevika Jankar", "FCO", "TO", "ICS", "Village", "Month", "Completion Date",
      "Main Activity", "Sub Activity",
      "OPG Training", "General Training/Meeting", "Input Demo INM", "Input Demo PM", "Exposer",
      *(has_cc ? ["CC Target"] : []),
      "Farmer Target", "Week 1", "Week 2", "Week 3", "Week 4", "Farmer Count"
    ]

    rows = @target_mapping_rows.map do |row|
      target = row[:target]
      week_vals = Array(row[:weekly_values]).presence || target.weekly_target_values
      farmer_count = Array(row[:farmer_ids]).reject(&:blank?).size

      [
        target.vrp&.name,
        target.fco_name.presence || target.fco_id,
        target_to_name_for(target),
        target.ics_name.presence || target.ics_id,
        target.village_name.presence || target.village_id,
        target.month_name,
        target.completion_date&.strftime("%d-%m-%Y"),
        Array(row[:main_activities]).join(", "),
        Array(row[:sub_activities]).join(", "),
        target.opg_training_target,
        target.week_wise_opg_target,
        target.input_demo_inm_target,
        target.input_demo_pm_target,
        target.ffs_target,
        *(has_cc ? [target.cc_target] : []),
        row[:target_quantity],
        week_vals[0], week_vals[1], week_vals[2], week_vals[3],
        farmer_count
      ]
    end

    send_xlsx(
      headers: headers,
      rows: rows,
      filename: "target-mappings-#{Time.current.strftime('%Y%m%d%H%M')}.xlsx",
      sheet_name: "Target Mappings"
    )
  end

  def visible_vrp_ics_mappings
    return VrpIcsMapping.all if admin_login?
    return VrpIcsMapping.where(vrp_id: current_app_user["id"]) if non_admin_vrp_login?

    VrpIcsMapping.where(created_by_type: current_app_user["record_type"], created_by_id: current_app_user["id"])
  end

  def current_app_user_id
    current_app_user&.dig("id")
  end

  def current_app_user_ids
    ([current_app_user_id] + legacy_current_app_user_ids).compact.uniq
  end

  def legacy_current_app_user_ids
    return [] unless defined?(ModuleRecord) && ModuleEntry.table_exists?

    username = current_app_user&.dig("username").to_s
    emails = current_app_user_emails
    return [] if username.blank? && emails.blank?

    ModuleEntry.where(module_slug: "new-user").select do |record|
      record.data["user_name"].to_s == username ||
        emails.include?(record.data["email"].to_s.strip.downcase)
    end.map(&:id)
  end

  def current_app_user_emails
    emails = [current_app_user&.dig("email")]

    if defined?(User) && User.table_exists?
      user = User.find_by(user_name: current_app_user&.dig("username")) || User.find_by(id: current_app_user_id)
      emails << user&.email
    end

    emails.compact_blank.map { |email| email.to_s.strip.downcase }.uniq
  end

  def assign_creator(record)
    record.created_by_type = current_app_user["record_type"]
    record.created_by_id = current_app_user["id"]
  end

  def edit_target_for_json
    return @edit_target_for_json if defined?(@edit_target_for_json)

    @edit_target_for_json = params[:edit_id].present? ? visible_target_mappings.find_by(id: params[:edit_id]) : nil
  end

  def admin_login?
    current_app_user["user_type"].to_s.strip.casecmp("admin").zero?
  end

  def non_admin_vrp_login?
    !admin_login? && current_app_user["record_type"].to_s == "Vrp"
  end

  def target_batch_records(target)
    return [] unless target

    signature = target_batch_signature(target)
    siblings = visible_target_mappings.where(
      vrp_id: target.vrp_id,
      month_name: target.month_name
    )
    matching_siblings = siblings.select { |record| target_batch_signature(record) == signature }
    batches = target_submission_batches(matching_siblings)
    found_batch = batches.find { |batch| batch.any? { |r| r.id == target.id } }
    found_batch || [target]
  end

  def edit_payload(target)
    return {} unless target

    batch = target_batch_records(target)
    primary = target
    training_key = TRAINING_TARGET_FIELDS.key(primary.activity_name.to_s)
    training_mode = training_key.present?

    {
      id: primary.id,
      vrp_id: primary.vrp_id.to_s,
      # Reopen the form on the picker that was used, otherwise saving an edit
      # would relabel a Block Wise target as ICS Wise.
      target_entry_mode: primary.has_attribute?(:target_entry_mode) ? primary.target_entry_mode.to_s : TargetMapping::ICS_WISE_ENTRY_MODE,
      fco_id: encoded_location_value(primary.fco_id, primary.fco_name),
      ics_id: encoded_location_value(primary.ics_id, primary.ics_name),
      village_id: encoded_location_value(primary.village_id, primary.village_name),
      village_ids: encoded_location_values(primary.village_id, primary.village_name),
      month_name: primary.month_name.to_s,
      completion_date: primary.completion_date&.strftime("%Y-%m-%d"),
      main_activity_type: training_mode ? "Training" : main_activity_type_for(primary.main_activity_name),
      main_activity_names: batch.map(&:main_activity_name).compact_blank.map(&:to_s).uniq,
      activity_names: batch.map(&:activity_name).compact_blank.map(&:to_s).uniq,
      target_quantity: target_number_value(primary.target_quantity),
      new_farmer_target_quantity: Array(primary.afl_ids).blank? && !training_mode ? target_number_value(primary.target_quantity) : "",
      training_targets: (TRAINING_TARGET_FIELDS.keys + ["cc"]).index_with do |key|
        target_number_value(primary.public_send("#{key}_target")) if primary.has_attribute?("#{key}_target")
      end,
      target_type: case main_activity_type_for(primary.main_activity_name).to_s.strip.downcase
      when "other" then "village"
      when "other with farmer" then "other_with_farmer"
      else "farmer"
      end,
      afl_ids: batch.flat_map { |t| normalized_afl_ids(t.afl_ids) }.uniq,
      weekly_plans: batch.index_by { |t| [normalize_activity_name(t.main_activity_name), normalize_activity_name(t.activity_name)].join("|") }
        .transform_values do |t|
          {
            monthly: target_number_value(t.target_quantity), week_1: t.week_1_target,
            week_2: t.week_2_target, week_3: t.week_3_target, week_4: t.week_4_target,
            afl_ids: normalized_afl_ids(t.afl_ids)
          }.transform_values { |value| value.nil? ? "" : value }
        end,
      # The saved Monthly/Week split, so editing shows the plan that was stored
      # instead of a blank table.
      weekly_plan: {
        monthly: target_number_value(primary.target_quantity),
        week_1: primary.week_1_target,
        week_2: primary.week_2_target,
        week_3: primary.week_3_target,
        week_4: primary.week_4_target
      }.transform_values { |value| value.nil? ? "" : value.to_s }
    }
  end

  def main_activity_type_for(main_activity_name)
    name = main_activity_name.to_s.strip.downcase
    return "Other" if name.blank?

    match = main_activity_type_map.find { |row| row[:main_activity].to_s.strip.downcase == name }
    match&.dig(:main_activity_type).presence || "Training"
  end

  def normalize_activity_name(value)
    value.to_s.downcase.gsub(/[^[:alnum:]]+/, " ").squish
  end

  # target_type is a form-only field and is never stored, so the saved target is
  # identified by the type of the indicator it was mapped against.
  def target_type_label_for(target)
    case main_activity_type_for(target&.main_activity_name).to_s.strip.downcase
    when "other with farmer" then "Other with Farmer"
    when "other" then "Other Target"
    else "Training"
    end
  end

  def target_number_value(value)
    return "" if value.blank?

    BigDecimal(value.to_s).to_s("F").sub(/\.0+\z/, "").sub(/(\.\d*?)0+\z/, '\\1')
  rescue ArgumentError
    value.to_s
  end

  def encoded_location_values(values, labels)
    ids = location_value_list(values)
    label_values = labels.to_s.split(",").map(&:strip)

    ids.map.with_index do |id, index|
      encoded_location_value(id, label_values[index])
    end
  end
  def training_target_opg_error
    targets = target_mapping_params[:training_targets]
    if training_target_mode? && !village_target_mode?
      missing = TRAINING_TARGET_FIELDS.keys.select { |key| !targets.respond_to?(:[]) || targets[key].blank? }
      if missing.any?
        labels = missing.map { |key| key == "ffs" ? "Exposer" : TRAINING_TARGET_FIELDS[key] }
        return "Please fill #{labels.join(', ')}. Enter 0 for sub-targets with no allocation."
      end
    end
    return unless targets.respond_to?(:[])

    supplied = TRAINING_TARGET_FIELDS.keys.select { |key| targets[key].present? }
    return "Training target values must be non-negative whole numbers." if supplied.any? { |key| integer_plan_value(targets[key]).nil? }
    return if supplied.empty?
    return "Please enter OPG Training before allocating the four training targets." if targets["opg_training"].blank?

    opg = integer_plan_value(targets["opg_training"])
    if targets["cc"].present?
      cc = integer_plan_value(targets["cc"])
      return "CC Target must be a non-negative whole number." if cc.nil?
      return "CC Target cannot exceed OPG Training (#{opg})." if cc > opg
    end
    breakdown = OPG_BREAKDOWN_KEYS.sum { |key| integer_plan_value(targets[key]).to_i }
    return if breakdown == opg

    "General Training/Meeting, Input Demo INM, Input Demo PM aur FFS ka total (#{breakdown}) OPG Training (#{opg}) ke equal hona chahiye; usse zyada nahi ho sakta."
  end


  def fetch_external_vrp_users
    fresh = Rails.cache.read(EXTERNAL_VRP_USERS_CACHE_KEY)
    return fresh if fresh.present?
    return Rails.cache.read(EXTERNAL_VRP_USERS_STALE_CACHE_KEY).presence || [] if Rails.cache.read(EXTERNAL_VRP_USERS_UNAVAILABLE_CACHE_KEY)

    # Puma workers share Rails.cache but not Ruby mutexes. Recheck the cache
    # under a cross-process lock so a cold catalogue needs one upstream fetch.
    catalogue_lock = Rails.env.production? ? SharedCatalogueCache.default : DashboardCacheFill
    catalogue_lock.synchronize([EXTERNAL_VRP_USERS_CACHE_KEY, "upstream"]) do
      fresh = Rails.cache.read(EXTERNAL_VRP_USERS_CACHE_KEY)
      next fresh if fresh.present?
      next Rails.cache.read(EXTERNAL_VRP_USERS_STALE_CACHE_KEY).presence || [] if Rails.cache.read(EXTERNAL_VRP_USERS_UNAVAILABLE_CACHE_KEY)

      uri = URI("https://asa.ploughmanagro.com/api/get_user_list")
      # This upstream catalogue is large.  It currently returns successfully
      # in several seconds, so a 1-2 second timeout turned healthy responses
      # into an empty JJ selector.  It is requested from its own Turbo frame,
      # therefore a bounded 15-second wait cannot hold the page navigation.
      response = Timeout.timeout(15) do
        Net::HTTP.start(uri.hostname, uri.port, use_ssl: true, open_timeout: 5, read_timeout: 12) { |http| http.get(uri.request_uri) }
      end
      payload = response.is_a?(Net::HTTPSuccess) ? JSON.parse(response.body) : {}
      users = if (payload["status"] == true || payload["status_code"] == 200) && payload["result"].is_a?(Array)
        payload["result"].filter_map do |u|
          name = u.dig("user_profile", "name").to_s.strip
          mobile = u["mobile_no"].to_s.strip.presence || u["username"].to_s.strip
          next if mobile.blank?

          { id: u["id"].to_s, name: name.presence || mobile, mobile_no: mobile,
            label: name.present? ? "#{name} (#{mobile})" : mobile }
        end.uniq { |u| u[:mobile_no] }.sort_by { |u| u[:name].downcase }
      else
        []
      end

      if users.present?
        Rails.cache.write(EXTERNAL_VRP_USERS_CACHE_KEY, users, expires_in: 10.minutes)
        Rails.cache.write(EXTERNAL_VRP_USERS_STALE_CACHE_KEY, users, expires_in: 24.hours)
        Rails.cache.delete(EXTERNAL_VRP_USERS_UNAVAILABLE_CACHE_KEY)
        users
      else
        Rails.cache.write(EXTERNAL_VRP_USERS_UNAVAILABLE_CACHE_KEY, true, expires_in: 30.seconds)
        Rails.cache.read(EXTERNAL_VRP_USERS_STALE_CACHE_KEY).presence || []
      end
    end
  rescue StandardError => error
    Rails.logger.warn("Unable to fetch external VRP users: #{error.class} - #{error.message}")
    Rails.cache.write(EXTERNAL_VRP_USERS_UNAVAILABLE_CACHE_KEY, true, expires_in: 30.seconds)
    Rails.cache.read(EXTERNAL_VRP_USERS_STALE_CACHE_KEY).presence || []
  end

  def fetch_external_mapped_farmers(mobile_no:, month:, year:)
    return { farmers: [], mapped_villages: [], count: 0 } if mobile_no.blank? || month.blank? || year.blank?

    cache_key = ["asa-jj-mapped-farmers-full", mobile_no, month, year].join(":")
    Rails.cache.fetch(cache_key, expires_in: 2.minutes, skip_nil: true) do
      uri = URI("https://asa.ploughmanagro.com/api/farmer")
      uri.query = URI.encode_www_form(MOBILE_NO: mobile_no, MONTH: month, YEAR: year)

      response = AsaApiClient.get(uri, open_timeout: 5, read_timeout: 12)
      return { farmers: [], mapped_villages: [], count: 0 } unless response.is_a?(Net::HTTPSuccess)

      payload = JSON.parse(response.body)
      return { farmers: [], mapped_villages: [], count: 0 } unless (payload["status"] == true || payload["status_code"] == 200) && payload["result"].is_a?(Array)

      # The upstream API expects the month name on some deployments, while
      # this report's select stores the month number. Retry an empty numeric
      # response using the canonical month name for compatibility.
      if payload["result"].empty? && month.to_i.between?(1, 12)
        uri.query = URI.encode_www_form(MOBILE_NO: mobile_no, MONTH: Date::MONTHNAMES[month.to_i], YEAR: year)
        response = AsaApiClient.get(uri, open_timeout: 5, read_timeout: 12)
        if response.is_a?(Net::HTTPSuccess)
          retry_payload = JSON.parse(response.body)
          payload = retry_payload if (retry_payload["status"] == true || retry_payload["status_code"] == 200) && retry_payload["result"].is_a?(Array)
        end
      end

      raw_results = payload["result"]

      mapped_villages = raw_results.filter_map do |row|
        grouping = row["grouping"].is_a?(Hash) ? row["grouping"] : {}
        address = row["address"].is_a?(Hash) ? row["address"] : {}
        vid = grouping["village_id"].presence || address["village_lg_code"].presence
        vname = grouping["village"].presence || address["village"].presence || row.dig("farmer", "village_name")
        next if vname.blank?

        { id: vid.to_s.presence || vname, name: vname }
      end.uniq { |v| [v[:id], v[:name].downcase] }.sort_by { |v| v[:name].downcase }

      farmers = raw_results.each_with_index.map do |row, index|
        farmer = row["farmer"].is_a?(Hash) ? row["farmer"] : {}
        family = row["family"].is_a?(Hash) ? row["family"] : {}
        address = row["address"].is_a?(Hash) ? row["address"] : {}
        grouping = row["grouping"].is_a?(Hash) ? row["grouping"] : {}
        lands = Array(row["lands"])

        khasra_no = lands.filter_map { |l| l["khasra_no"].presence || l["plot_no"].presence }.compact_blank.join(", ")
        total_area = lands.sum { |l| l["total_area"].to_f }.round(3)
        crop_names = lands.flat_map { |l| Array(l["crops"]) }.filter_map { |c| c["crop_name"].presence }.compact_blank.uniq.join(", ")

        {
          sl_no: index + 1,
          farmer_unique_id: farmer["farmer_unique_id"].presence || "-",
          farmer_name: farmer["farmer_name"].presence || "-",
          father_husband_name: farmer["father_husband_name"].presence || family["head_of_family_male"].presence || "-",
          mobile_no: farmer["mobile_no"].presence || "-",
          gender: farmer["gender"].presence || "-",
          social_category: family["social_category"].presence || "-",
          economic_category: family["social_economic_category"].presence || "-",
          village_name: grouping["village"].presence || address["village"].presence || farmer["village_name"].presence || "-",
          village_id: grouping["village_id"].presence || address["village_lg_code"].presence || "-",
          gp_name: address["gram_panchayat"].presence || "-",
          block_name: address["block"].presence || "-",
          district_name: address["district"].presence || "-",
          fco_name: farmer["fco_name"].presence || "-",
          khasra_no: khasra_no.presence || "-",
          land_area: total_area > 0 ? total_area : "-",
          crop_names: crop_names.presence || "-",
          status: row["status"].presence || "Pending",
          vrp_user: family["user"].presence || "-"
        }
      end

      {
        farmers: farmers,
        mapped_villages: mapped_villages,
        count: farmers.size
      }
    end
  rescue StandardError => error
    Rails.logger.warn("Unable to fetch external mapped farmers: #{error.class} - #{error.message}")
    { farmers: [], mapped_villages: [], count: 0 }
  end

  def send_jj_mapped_farmers_xlsx
    headers = [
      "S.No",
      "Farmer Unique ID",
      "Farmer Name",
      "Father / Husband Name",
      "Mobile No",
      "Gender",
      "Social Category",
      "Economic Category",
      "Village Name",
      "Gram Panchayat",
      "Block",
      "District",
      "FCO Name",
      "Khasra / Plot No",
      "Land Area (Ha)",
      "Crops",
      "Status",
      "Assigned VRP / User"
    ]

    rows = @farmers.map do |f|
      [
        f[:sl_no],
        f[:farmer_unique_id],
        f[:farmer_name],
        f[:father_husband_name],
        f[:mobile_no],
        f[:gender],
        f[:social_category],
        f[:economic_category],
        f[:village_name],
        f[:gp_name],
        f[:block_name],
        f[:district_name],
        f[:fco_name],
        f[:khasra_no],
        f[:land_area],
        f[:crop_names],
        f[:status],
        f[:vrp_user]
      ]
    end

    filename = "JJ_Mapped_Farmers_#{@selected_mobile_no}_#{@selected_month}_#{@selected_year}.xlsx"
    send_xlsx(headers: headers, rows: rows, filename: filename, sheet_name: "Mapped Farmers")
  end
end
