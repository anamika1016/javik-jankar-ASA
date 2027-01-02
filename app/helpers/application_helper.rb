module ApplicationHelper
  # Production Rails.cache is Solid Cache, so even a sidebar cache hit issues a
  # database query. This badge is non-authoritative UI state and was already
  # allowed to be up to two minutes old; retain that TTL in each web process
  # without making every rendered layout contend for the database.
  SIDEBAR_PENDING_MEMORY_CACHE = ActiveSupport::Cache::MemoryStore.new(size: 2.megabytes)
  # Branding is display-only (logo and stakeholder name), never an access
  # decision. Keep these read-mostly records out of the request path instead of
  # repeatedly loading the same master records on every page.
  BRANDING_MEMORY_CACHE = ActiveSupport::Cache::MemoryStore.new(size: 4.megabytes)
  LOCATION_SELECT_MEMORY_CACHE = ActiveSupport::Cache::MemoryStore.new(size: 32.megabytes)

  def cached_location_select_options(options, selected = nil)
    return options_for_select(options, selected) unless options.is_a?(Array) && options.length >= 100

    # Selection and exact option bytes belong in the key: names, order,
    # disabled values and HTML-safety changes must take effect immediately.
    key = ["location-select-html-v1", Digest::SHA256.hexdigest(Marshal.dump([options, selected]))]
    cache = Rails.env.test? ? Rails.cache : LOCATION_SELECT_MEMORY_CACHE
    html = DashboardCacheFill.synchronize(key) do
      cache.fetch(key, expires_in: 1.hour) { String.new(options_for_select(options, selected)) }
    end
    html.html_safe
  end

  # Section headings used by the Training Form (show.html.erb). The edit-request
  # page reuses them so a reviewer sees the changes laid out exactly like the
  # form they were made on.
  TRAINING_FORM_SECTIONS = {
    "Month" => ["01", "Location & reporting period"],
    "Trainer Name" => ["02", "Trainer & resource persons"],
    "Training Date" => ["03", "Training details"],
    "Farmer Count" => ["04", "Farmer participation"],
    "Photo Front View" => ["05", "Photos & documentation"]
  }.freeze

  # Farmer id lists are stored as raw ids. Show the same identity the Training
  # Form shows while selecting them -- name, father, tracenet -- so a reviewer
  # can tell who was added or removed. Ids with no AFL row stay as-is.
  # A transfer option stores a trailing record id so the saved value can be
  # resolved back to a Jeevika Jankar. Keep that out of what people read.
  def jeevika_jankar_transfer_display(label)
    label.to_s.sub(/\s*-\s*\d+\s*\z/, "").strip.presence || label.to_s
  end

  # The register answers with booleans, nulls, nested rows and image URLs in
  # the same payload. Render each as something a person can read.
  def farmer360_value(value)
    case value
    when true then "Yes"
    when false then "No"
    when nil then "-"
    when Array, Hash then value.to_json
    else
      text = value.to_s.strip
      return "-" if text.blank? || text.match?(/\A(?:null|nil|undefined)\z/i)
      return link_to("Open", text, target: "_blank", rel: "noopener") if text.match?(%r{\Ahttps?://})

      text
    end
  end

  # Date on one line and the clock time under it, so a column of logins can
  # be scanned for "when" without the rows growing wide.
  def farmer_login_time(value)
    return "-" if value.blank?

    time = value.in_time_zone
    safe_join([time.strftime("%d %b %Y"), tag.small(time.strftime("%I:%M %p"), class: "farmer-sub")])
  end

  def farmer_identity_meta(village, father, tracenet)
    [["Village", village], ["Father", father], ["Tracenet", tracenet]].map do |label, raw|
      value = raw.to_s.strip
      value = "-" if value.blank? || value.match?(/\A(?:null|nil|undefined)\z/i)
      "#{label}: #{value}"
    end.join(" | ")
  end

  def training_farmer_labels(ids)
    ids = Array(ids).map(&:to_s).compact_blank.uniq
    return {} if ids.empty? || !"Afl".safe_constantize&.table_exists?

    @training_farmer_label_cache ||= {}
    missing = ids - @training_farmer_label_cache.keys
    if missing.any?
      Afl.where(id: missing).select(:id, :farmer_name, :village_name, :father_name, :tracenet_no).each do |farmer|
        @training_farmer_label_cache[farmer.id.to_s] = {
          name: farmer.farmer_name.to_s.strip.presence || "Farmer ##{farmer.id}",
          meta: farmer_identity_meta(farmer.village_name, farmer.father_name, farmer.tracenet_no)
        }
      end

      still_missing = (missing - @training_farmer_label_cache.keys).select { |id| id !~ /\A\d+\z/ }
      if still_missing.any?
        resolve_external_farmer_labels_for_approval(still_missing)
      end

      (missing - @training_farmer_label_cache.keys).each do |id|
        @training_farmer_label_cache[id] = { name: "Farmer ##{id}", meta: "not in AFL master" }
      end
    end
    @training_farmer_label_cache.slice(*ids)
  end

  def resolve_external_farmer_labels_for_approval(farmer_ids)
    needed = Set.new(farmer_ids)
    village_ids = []

    if defined?(@revision) && @revision.respond_to?(:data)
      record_id = @revision.data["record_id"]
      if record_id.present?
        record = ModuleEntry.find_by(id: record_id)
        target_id = record&.data&.[]("target_mapping_id")
        target = TargetMapping.find_by(id: target_id) if target_id.present?
        if target
          raw_vid = target.village_id
          village_ids = raw_vid.is_a?(String) && raw_vid.start_with?("[") ? (JSON.parse(raw_vid) rescue []) : Array(raw_vid)
          village_ids = village_ids.flatten.map(&:to_s).reject(&:blank?)
        end
      end
    end

    return if village_ids.empty?

    require "net/http"
    village_ids.each do |vid|
      break if needed.empty?
      begin
        uri = URI("https://asa.ploughmanagro.com/api/farmers/get_farmers.json")
        page = 1
        loop do
          uri.query = URI.encode_www_form(data_type: "detail", type: "village", village_id: vid, page: page, per_page: 500)
          resp = Net::HTTP.start(uri.hostname, uri.port, use_ssl: true, open_timeout: 4, read_timeout: 12) { |http| http.get(uri.request_uri) }
          break unless resp.is_a?(Net::HTTPSuccess)
          payload = JSON.parse(resp.body)
          break if payload["success"] == false
          page_rows = Array(payload["data"])
          page_rows.each do |row|
            farmer = row["farmer"].is_a?(Hash) ? row["farmer"] : row
            fid = (farmer["farmer_unique_id"].presence || farmer["id"].presence).to_s
            next unless needed.include?(fid)

            father = farmer["father_husband_name"].presence || farmer["father_name"].presence
            tracenet = farmer["tracenet_id"].presence || farmer["tracenet_no"].presence
            @training_farmer_label_cache[fid] = {
              name: farmer["farmer_name"].to_s.strip.presence || "Farmer ##{fid}",
              meta: farmer_identity_meta(farmer["village_name"].presence || row.dig("address", "village").presence || row.dig("grouping", "village"), father, tracenet)
            }
            needed.delete(fid)
          end
          break if page_rows.empty? || needed.empty?
          total = Integer(payload["count"]) rescue nil
          break if total && page_rows.size >= total
          page += 1
        end
      rescue StandardError => e
        Rails.logger.warn("training_farmer_labels external fetch for village #{vid}: #{e.message}")
      end
    end
  end

  # Extra record keys the form stores but does not list as fields. The geo-tagged
  # photo belongs with Photos; the farmer selection gets the same "Select target
  # farmers" section the form uses.
  TRAINING_SECTION_EXTRAS = {
    "05" => [["training_photo_upload_with_geo_tag", "Training Photo Upload with Geo Tag"]]
  }.freeze
  TRAINING_FARMER_SECTION = ["06", "Select target farmers", [["selected_farmer_ids", "Target Farmers"]]].freeze
  # Internal duplicates of fields already shown, plus bookkeeping keys. Showing
  # them again only adds noise for the approver.
  TRAINING_HIDDEN_KEYS = %w[
    selected_farmer_names main_activity_type trainee_department
    training_subject training_topic target_mapping_id target_mapping_ids
    main_activities sub_activities geo_latitude geo_longitude
  ].freeze

  # Lay the edit request out exactly like the Training Form: same sections, same
  # field order, every filled field shown so a reviewer reads it as the form.
  # Each entry carries :changed so the view can highlight edits.
  def training_edit_request_sections(changed_keys, all_keys: [])
    changed = changed_keys.map(&:to_s)
    known = (changed + all_keys.map(&:to_s)).uniq
    resolve = ->(key) { known.find { |c| c == key || c.tr("-", "_") == key.tr("-", "_") } || key }
    build = ->(key, label) { { key: key, label: label, changed: changed.include?(key) } }

    sections = []
    current = nil
    close = lambda do
      next unless current
      Array(TRAINING_SECTION_EXTRAS[current[:number]]).each do |key, label|
        actual = resolve.(key)
        current[:fields] << build.(actual, label)
      end
      sections << current if current[:fields].any?
    end

    Array(ModulesController::MODULES.dig("training-form", :fields)).each do |field|
      heading = TRAINING_FORM_SECTIONS[field]
      if heading
        close.call
        current = { number: heading[0], title: heading[1], fields: [] }
      end
      current ||= { number: "01", title: "Details", fields: [] }
      current[:fields] << build.(resolve.(field.parameterize(separator: "_")), field)
    end
    close.call

    number, title, fields = TRAINING_FARMER_SECTION
    farmer_fields = fields.map { |key, label| build.(resolve.(key), label) }
    sections << { number: number, title: title, fields: farmer_fields }
    sections
  end

  # Stored upload paths can outlive the file on disk (restored DB, or a deploy
  # that wiped public/uploads). Split them so the form links what is really
  # there and reports the rest, instead of rendering links that 404.
  def partition_existing_uploads(urls)
    Array(urls).partition do |url|
      text = url.to_s
      next true unless text.start_with?("/uploads/module_records/")

      filename = text[%r{\A/uploads/module_records/([^/?#]+)\z}, 1]
      next false if filename.blank?

      # Mirror UploadsController's guard: anything that is not a plain filename
      # can never be served, so report it as missing rather than linking it.
      decoded = CGI.unescape(filename)
      next false unless decoded == File.basename(decoded)

      UploadsController::MODULE_RECORD_UPLOAD_ROOT.join(decoded).file?
    end
  end

  SIDEBAR_SECTIONS = [
    {
      title: "LG Directory",
      icon: "▦",
      links: [
        ["All List", :module, "lg-directory-list"],
        ["State Entry", :module, "state-master"],
        ["District Entry", :module, "district-master"],
        ["Block Entry", :module, "block-master"],
        ["GP Entry", :module, "gram-panchayat-master"],
        ["Village Entry", :module, "village-master"],
        ["Month Entry", :module, "month-master"]
      ]
    },
    {
      title: "Stakeholder",
      icon: "▩",
      links: [
        ["Stakeholder Name", :module, "stakeholder-master"],
        ["Stakeholder Person Type", :module, "stakeholder-role"],
        ["Role", :module, "role-name"]
      ]
    },
    {
      title: "Office Setup",
      icon: "▧",
      links: [
        ["Parent Office Add", :module, "parent-office-add"],
        ["Office Category Add", :module, "office-category-add"],
        ["Sub Office Add", :module, "office-mapping-add"],
        ["Office List", :module, "office-list"],
        ["ASA360 Mapping", :route, :asa360_mapping_path]
      ]
    },
    {
      title: "Activity Setup",
      icon: "▤",
      links: [
        ["Project Add", :module, "project-master"],
        ["Main Activity", :module, "add-activity-group"],
        ["Main Activity List", :module, "activity-group-list"],
        ["Sub Activity", :module, "add-vrp-activity"],
        ["Sub Activity List", :module, "vrp-activity-list"]
      ]
    },
    {
      title: "Crop",
      icon: "▥",
      links: [
        ["Crop Season", :module, "crop-season-master"],
        ["Crop Type", :module, "crop-type-master"],
        ["Crop", :module, "crop-master"],
        ["Sell Crop Requests", :route, :sell_crop_requests_path]
      ]
    },
    {
      title: "Seed",
      icon: "▥",
      links: [
        ["Seed Crop Name", :module, "seed-crop-master"],
        ["Seed Variety", :module, "seed-variety-master"],
        ["Seed Product Name", :module, "seed-product-master"],
        ["Seed Purchase Requests", :route, :seed_purchase_requests_path]
      ]
    },
    {
      title: "Unit",
      icon: "▥",
      links: [
        ["Unit Master", :module, "unit-master"]
      ]
    },
    {
      title: "User Register",
      icon: "▩",
      links: [
        ["All User", :route, :users_path],
        ["Registration", :route, :new_user_path]
      ]
    },
    {
      title: "User Mapping",
      icon: "▧",
      links: [
        ["User Hierarchy Mapping", :module, "user-hierarchy-mapping"],
        ["Cluster Incharge Under Jeevika Jankar User", :module, "user-hierarchy-list"],
        ["Jeevika Jankar Transfer", :module, "jeevika-jankar-transfer"],
        ["Jeevika Jankar Transfer List", :module, "jeevika-jankar-transfer-list"]
      ]
    },
    {
      title: "Resource Person Type",
      icon: "▧",
      links: [
        # ["Resource Person Type", :module, "role-management"],
        # ["User Management Person Type", :module, "user-management-role"],
        # ["Person Type", :module, "person-type"],
        ["Access Control", :module, "access-control"],
        ["Access Control List", :module, "access-control-list"]
      ]
    },
    {
      title: "Jeevika Jankar Registration",
      icon: "▥",
      links: [
        ["Add Jeevika Jankar Type", :module, "add-vrp-type"],
        ["Jeevika Jankar Registration", :route, :new_vrp_path],
        ["Jeevika Jankar List", :route, :vrps_path],
        ["Jeevika Jankar Approval Queue", :route, :approvals_vrps_path],
        ["Jeevika Jankar Approval Form", :module, "approval-master"],
        ["Jeevika Jankar Approval List", :module, "approval-list"],
        ["Accepted Agreement by Jeevika Jankar", :route, :vrp_agreements_path]
      ]
    },
    # {
    #   title: "Bill Management",
    #   icon: "▧",
    #   links: [
    #     ["Bill Entry", :module, "vrp-bill-add"],
    #     ["Bill List", :module, "vrp-bill-list"]
    #   ]
    # },
    {
      title: "Target Mapping",
      icon: "▤",
      links: [
        ["AFL Upload", :route, :afls_path],
        # ["VRP ICS Mapping", :route, :vrp_ics_mappings_path],
        ["Target Mapping Master", :route, :target_mappings_path],
        ["Recent Target Mappings", :route, :recent_target_mappings_path],
        ["JJ Mapped Farmers", :route, :jj_mapped_farmers_path],
        ["Target Mapping Deadline", :module, "target-mapping-deadline"]
      ]
    },
    {
      title: "Farmer Target",
      icon: "▥",
      links: [
        # ["Farmer Training Topic Mapping", :module, "training-topic-mapping"],
        ["Training Form", :module, "training-form"],
        ["Training Form List", :module, "training-form-list"],
        ["Other Target", :module, "other-target"],
        ["Other Target List", :module, "other-target-list"],
        ["Other Target with Farmer", :module, "other-target-with-farmer"],
        ["Other Target with Farmer List", :module, "other-target-with-farmer-list"],
      ]
    },
    # {
    #   title: "ICS MASTER",
    #   icon: "▥",
    #   links: [
    #     ["ICS Master", :module, "ics-master"]
    #   ]
    # },
    {
      title: "Jeevika Jankar Bill",
      icon: "▧",
      links: [
        ["Bill Process", :module, "jeevika-jankar-bill-process"],
        ["Bill List", :module, "jeevika-jankar-bill-list"],
        ["Observation List", :module, "jeevika-jankar-observation-list"],
        ["Payment List", :module, "jeevika-jankar-payment-list"],
        ["Payment List Detail", :module, "jeevika-jankar-payment-list-detail"],
        ["Completed Payment List", :module, "jeevika-jankar-completed-payment-list"],
        ["Bill Process Deadline", :module, "bill-process-deadline"],
        ["Bill Approval Deadline", :module, "bill-approval-deadline"]
      ]
    },
    {
      title: "JJ Exam",
      icon: "▨",
      links: [
        ["Exam Setup", :route, :jj_quizzes_path]
      ]
    },
    {
      title: "Login Detail by App",
      icon: "▣",
      links: [
        ["JJ App Login Detail", :route, :app_user_logins_path]
      ]
    },
    {
      title: "Farmer 360",
      icon: "▤",
      links: [
        ["Farmer 360 Details", :route, :farmer360_path],
        ["Farmer App Logins", :route, :farmer_app_logins_path],
        ["Bank Verifications", :route, :bank_verifications_path],
        ["Farmer News", :route, :farmer_news_index_path],
        ["Farmer Videos", :route, :farmer_videos_path],
        ["Video Views", :route, :farmer_video_views_path],
        ["News Views", :route, :farmer_news_views_path],
        ["Farmer FAQ", :route, :farmer_faqs_path],
        ["Farmer Chatroom", :route, :farmer_chatrooms_path],
        ["Farmer Weather", :route, :farmer_weather_path],
        ["Pest & Disease Updates", :route, :farmer_pest_disease_path]
      ]
    },
  ].freeze

  def sidebar_sections
    return @sidebar_sections if defined?(@sidebar_sections)
    return visible_vrp_sidebar_sections if vrp_login_user?

    allowed_keys = allowed_sidebar_keys
    return @sidebar_sections = SIDEBAR_SECTIONS if allowed_keys.nil?

    @sidebar_sections = SIDEBAR_SECTIONS.filter_map do |section|
      allowed_links = section[:links].select { |link| allowed_keys.include?(sidebar_access_key(link)) }
      section.merge(links: allowed_links) if allowed_links.any?
    end
  end

  def sidebar_link_path(link)
    _label, type, target = link
    type == :module ? module_path(target) : public_send(target)
  end

  def sidebar_link_active?(link)
    _label, type, target = link

    if type == :module
      request.path.include?(target)
    else
      request.path == public_send(target)
    end
  end

  def sidebar_section_active?(section)
    section[:links].any? { |link| sidebar_link_active?(link) }
  end

  def sidebar_link_has_pending?(link)
    label, _type, _target = link
    @sidebar_pending_flags ||= compute_sidebar_pending_flags
    @sidebar_pending_flags[label.to_s]
  end

  # The parent menu stays collapsed by default, so it carries the same dot as
  # soon as any link inside it is waiting on this user.
  def sidebar_section_has_pending?(section)
    Array(section[:links]).any? { |link| sidebar_link_has_pending?(link) }
  end

  def compute_sidebar_pending_flags
    flags = {}
    if defined?(TrainingEditApproval) && current_app_user.present?
      cache_key = ["sidebar_pending", current_app_user["id"]]
      has_pending = sidebar_pending_cache.fetch(cache_key, expires_in: 2.minutes) do
        TrainingEditApproval.summaries_for(current_app_user, pending_only: true)
          .any? { |revision| TrainingEditApproval.can_decide?(revision, current_app_user) }
      end
      flags["Training Form List"] = has_pending
    end
    flags
  end

  def sidebar_pending_cache
    # Tests intentionally use the configured store: they update an approval in
    # the same example and assert the visible result immediately. Production
    # uses the local store above so a cache *read* never becomes another SQL
    # query through Solid Cache.
    Rails.env.test? ? Rails.cache : SIDEBAR_PENDING_MEMORY_CACHE
  end

  def sidebar_access_key(link)
    label, _type, _target = link
    {
      "Jeevika Jankar Registration" => "vrp-registration",
      "Jeevika Jankar List" => "vrp-list",
      "Jeevika Jankar Approval Queue" => "vrp-approval-queue",
      "Jeevika Jankar Approval Form" => "vrp-approval-form",
      "Jeevika Jankar Approval List" => "vrp-approval-list",
      "Jeevika Jankar Targets" => "vrp-targets",
      # The link was renamed from "Farmer 360"; keep its original permission
      # key so access already granted under that name still applies.
      "Farmer 360 Details" => "farmer-360"
    }.fetch(label.to_s, label.parameterize)
  end

  def resource_person_label(label)
    {
      "Stakeholder" => "Stakeholder Category",
      "Role" => "Role",
      "Role Name" => "Role Name",
      "Stakeholder Role" => "Stakeholder Person Type",
      "User Management Role" => "User Management Person Type",
      "Person Type" => "Person Type",
      "Parent Office" => "Parent Office Name",
      "Sub Office Name" => "Sub Office Name",
      "ICS / Block" => "ICS Name",
      "Gram Name" => "Village Name",
      "VRP Type" => "Jeevika Jankar Type",
      "Select VRP Type" => "Select Jeevika Jankar Type",
      "VRP Type Name" => "Jeevika Jankar Type Name",
      "Jeevika Jankar Type" => "Jeevika Jankar Type",
      "Jeevika Jankar Type Name" => "Jeevika Jankar Type Name",
      "Activity Group" => "Main Activity",
      "Activity Group Name" => "Main Activity Name",
      "Activity Name" => "Sub Activity Name",
      "VRP Activity" => "Sub Activity",
      "Farmer Count" => "Farmer Count",
      "External Input" => "External mamber",
      "External Member" => "External mamber",
      "External मेम्बर" => "External mamber",
      "PAPL Staff Name" => "ASA Staff Name",
      "VRP" => "Jeevika Jankar",
      "Select VRP" => "Select Jeevika Jankar",
      "VRP Name" => "Jeevika Jankar Name",
      "VRP Registration" => "Jeevika Jankar Registration",
      "VRP List" => "Jeevika Jankar List",
      "VRP Approval Queue" => "Jeevika Jankar Approval Queue",
      "VRP Approval Form" => "Jeevika Jankar Approval Form",
      "VRP Approval List" => "Jeevika Jankar Approval List",
      "VRP Targets" => "Jeevika Jankar Targets"
    }.fetch(label.to_s, label)
  end

  def allowed_sidebar_keys
    return @allowed_sidebar_keys if defined?(@allowed_sidebar_keys)
    return nil unless current_app_user.present?
    return nil if admin_access_user?
    return @allowed_sidebar_keys = [] unless defined?(ModuleRecord) && ModuleEntry.table_exists?

    # Computing these reads the access-control records once - a single small
    # query. The cache that used to wrap it costs more than that on this
    # deployment: the store lives in the database, so a lookup was one query for
    # the fingerprint that built the key plus another to read the entry, and a
    # miss added a delete and an insert on top. Reading the records directly is
    # fewer queries for the same answer, and it is still computed once per
    # request by the memo above.
    #
    # The rescue that used to sit here existed for cache failures and fell back
    # to this same computation. With no cache left there is nothing for it to
    # catch, and swallowing an error here would hand back an empty list - which
    # reads as "no permissions" and would silently empty somebody's menu.
    @allowed_sidebar_keys = compute_allowed_sidebar_keys
  end

  def compute_allowed_sidebar_keys
    access_records = active_sidebar_access_records
      .select do |record|
        data = record_data(record)
        record_stakeholder = data["stakeholder_name"].presence || data["stakeholder"]
        stakeholder_match = access_value_matches?(record_stakeholder, current_app_user["stakeholder"])
        record_stakeholder_role = data["stakeholder_role"].presence || data["stakeholder_person_type"]
        stakeholder_role_match = access_value_matches?(record_stakeholder_role, current_app_user["stakeholder_role"])
        record_role = data["role"].presence || data["role_name"]
        role_match = access_value_matches?(record_role, current_app_user["role"])
        record_role_name = data["role"].present? ? data["role_name"] : nil
        role_name_match = access_value_matches?(record_role_name, current_app_user["role_name"])
        record_user_management_role = data["user_management_role"].presence || data["user_management_person_type"]
        user_management_role_match = access_value_matches?(record_user_management_role, current_app_user["user_management_role"])
        record_person_type = data["person_type"]
        person_type_match = access_value_matches?(record_person_type, current_app_user["person_type"])
        record_vrp_type = data["jeevika_jankar_type"].presence || data["vrp_type"].presence || data["select_vrp_type"]
        vrp_type_match = access_value_matches_any?(record_vrp_type, current_app_user["vrp_types"])
        can_view = data["can_view"].blank? || data["can_view"].to_s.casecmp("Yes").zero?
        next can_view && record_vrp_type.present? && vrp_type_match if vrp_login_user?

        stakeholder_match && stakeholder_role_match && role_match && role_name_match && user_management_role_match && person_type_match && vrp_type_match && can_view
      end

    access_records.flat_map do |record|
      data = record_data(record)
      access_values(data["sub_module_names"].presence || data["sub_module_name"])
        .flat_map { |name| sidebar_access_name_keys(name) }
    end.uniq
  end

  def active_sidebar_access_records
    @active_sidebar_access_records ||= (ModuleMirror.relation_for("access-control") || ModuleEntry.where(module_slug: "access-control"))
      .where.not("COALESCE(LOWER(BTRIM(data::jsonb ->> 'deleted')), '') IN (?)", %w[1 true yes deleted])
      .where.not("COALESCE(LOWER(BTRIM(data::jsonb ->> 'is_deleted')), '') IN (?)", %w[1 true yes deleted])
      .where.not("COALESCE(LOWER(BTRIM(data::jsonb ->> 'discarded')), '') IN (?)", %w[1 true yes deleted])
      .where("COALESCE(BTRIM(data::jsonb ->> 'status'), '') = '' OR LOWER(BTRIM(data::jsonb ->> 'status')) = 'active'")
      .order(created_at: :desc)
      .to_a
  end

  def sidebar_access_name_keys(name)
    keys = [name.presence&.parameterize].compact
    keys << "news-views" if name.to_s.strip == "Farmer News"
    keys << "vrp-approval-queue" if ["VRP Approval", "Jeevika Jankar Approval", "Jeevika Jankar Approval Queue"].include?(name.to_s.strip)
    keys << "vrp-approval" if ["VRP Approval Queue", "Jeevika Jankar Approval Queue"].include?(name.to_s.strip)
    if ["VRP Registration", "Jeevika Jankar Registration"].include?(name.to_s.strip)
      keys.concat(["vrp-registration", "jeevika-jankar-registration"])
    end
    if ["VRP List", "Jeevika Jankar List"].include?(name.to_s.strip)
      keys.concat(["vrp-list", "jeevika-jankar-list"])
    end
    # Either spelling of the renamed Farmer 360 link grants the other.
    if ["Farmer 360", "Farmer 360 Details"].include?(name.to_s.strip)
      keys.concat(["farmer-360", "farmer-360-details"])
    end
    if ["VRP Approval Form", "Jeevika Jankar Approval Form"].include?(name.to_s.strip)
      keys.concat(["vrp-approval-form", "jeevika-jankar-approval-form", "approval-master"])
    end
    if ["VRP Approval List", "Jeevika Jankar Approval List"].include?(name.to_s.strip)
      keys.concat(["vrp-approval-list", "jeevika-jankar-approval-list", "approval-list"])
    end
    if ["VRP Type", "Add Jeevika Jankar Type", "Jeevika Jankar Type"].include?(name.to_s.strip)
      keys.concat(["vrp-type", "add-jeevika-jankar-type", "jeevika-jankar-type"])
    end
    # Farmer Target permissions are independent.  Granting Training Form,
    # for example, must not also expose Seed/ASA360/Other Target menus.
    case name.to_s.strip
    when "Farmer Training Form", "Training Form", "Farmer Target Form"
      keys.concat(["farmer-training-form", "training-form", "farmer-target-form"])
    when "Farmer Training Form List", "Training Form List", "Farmer Target Form List"
      keys.concat(["farmer-training-form-list", "training-form-list", "farmer-target-form-list"])
    when "Seed Distribution Target Form"
      keys << "seed-distribution-target"
    when "PAPL360 Targate", "PAPL360 Target Form", "ASA360 Targate", "ASA360 Target Form"
      keys << "papl360-target"
    when "PAPL360 Targate List", "ASA360 Targate List"
      keys << "papl360-target-list"
    end
    if ["Target Mapping Master", "Target Mapping", "VRP Targets", "Target Mapped JJ"].include?(name.to_s.strip)
      keys.concat(["target-mapping-master", "target-mapping", "vrp-targets", "target-mapped-jj"])
    end
    if ["Recent Target Mappings", "Recent Target Mapping List", "Target Mapping List"].include?(name.to_s.strip)
      keys.concat(["recent-target-mappings", "recent-target-mapping-list", "target-mapping-list"])
    end
    if ["JJ Mapped Farmers", "Jeevika Jankar Mapped Farmers", "Mapped Farmer List"].include?(name.to_s.strip)
      keys.concat(["jj-mapped-farmers", "jeevika-jankar-mapped-farmers"])
    end
    if ["Bill Process", "Jeevika Jankar Bill", "Jeevika Jankar Bill Process"].include?(name.to_s.strip)
      keys.concat(["bill-process", "jeevika-jankar-bill", "jeevika-jankar-bill-process"])
    end
    if ["Bill List", "Jeevika Jankar Bill List"].include?(name.to_s.strip)
      keys.concat(["bill-list", "jeevika-jankar-bill-list"])
    end
    if ["Observation List", "Jeevika Jankar Observation List"].include?(name.to_s.strip)
      keys.concat(["observation-list", "jeevika-jankar-observation-list"])
    end
    if ["Payment List", "Jeevika Jankar Payment List"].include?(name.to_s.strip)
      keys.concat(["payment-list", "jeevika-jankar-payment-list"])
    end
    if ["Payment List Detail", "Jeevika Jankar Payment List Detail"].include?(name.to_s.strip)
      keys.concat(["payment-list-detail", "jeevika-jankar-payment-list-detail"])
    end
    if ["Completed Payment List", "Jeevika Jankar Completed Payment List"].include?(name.to_s.strip)
      keys.concat(["completed-payment-list", "jeevika-jankar-completed-payment-list"])
    end
    if ["Office List", "Office Detail List"].include?(name.to_s.strip)
      keys.concat(["office-list", "office-detail-list"])
    end
    if ["JJ Exam", "Jeevika Jankar Exam", "Exam Setup"].include?(name.to_s.strip)
      keys.concat(["jj-exam", "exam-setup"])
    end
    keys.uniq
  end

  def access_values(value)
    Array(value)
      .flat_map { |item| item.to_s.split(",") }
      .map(&:strip)
      .reject(&:blank?)
  end

  def access_value_matches?(record_value, user_value)
    record_value.blank? || (user_value.present? && record_value.to_s.strip.casecmp(user_value.to_s.strip).zero?)
  end

  def access_value_matches_any?(record_value, user_values)
    return true if record_value.blank?

    Array(user_values).any? { |value| value.to_s.strip.casecmp(record_value.to_s.strip).zero? }
  end

  def admin_access_user?
    current_app_user["user_type"].to_s.strip.casecmp("admin").zero?
  end

  def vrp_login_user?
    current_app_user&.dig("record_type").to_s == "Vrp"
  end

  def current_vrp_identity_url
    return unless vrp_login_user?

    vrp_id = current_app_user&.dig("id").presence
    return if vrp_id.blank?

    "http://krai.ploughmanagro.com/VRP_ID:#{vrp_id}"
  end

  def vrp_sidebar_sections
    [
      {
        title: "Target Mapping",
        icon: "▨",
        links: [
          ["Target Mapped JJ", :route, :target_mappings_path],
          ["JJ Mapped Farmers", :route, :jj_mapped_farmers_path]
        ]
      },
      {
        title: "Farmer Target",
        icon: "▥",
      links: [
        ["Training Form", :module, "training-form"],
        ["Training Form List", :module, "training-form-list"],
        ["Other Target", :module, "other-target"],
        ["Other Target List", :module, "other-target-list"],
        ["Other Target with Farmer", :module, "other-target-with-farmer"],
        ["Other Target with Farmer List", :module, "other-target-with-farmer-list"],
        ]
      },
      {
        title: "Jeevika Jankar Bill",
        icon: "▧",
        links: [
          ["Bill Process", :module, "jeevika-jankar-bill-process"],
          ["Bill List", :module, "jeevika-jankar-bill-list"],
          ["Observation List", :module, "jeevika-jankar-observation-list"],
          ["Payment List", :module, "jeevika-jankar-payment-list"],
          ["Payment List Detail", :module, "jeevika-jankar-payment-list-detail"],
          ["Completed Payment List", :module, "jeevika-jankar-completed-payment-list"]
        ]
      },
      {
        title: "JJ Exam",
        icon: "▨",
        links: [
          ["Start Exam", :route, :jj_exam_login_path]
        ]
      }
    ]
  end

  def visible_vrp_sidebar_sections
    allowed_keys = allowed_sidebar_keys
    sections = vrp_sidebar_sections

    sections.filter_map do |section|
      if section[:links].any? { |link| ["Target Mapped JJ", "Start Exam", "JJ Mapped Farmers"].include?(link.first) }
        next section
      end

      next if allowed_keys.blank?

      allowed_links = section[:links].select { |link| allowed_keys.include?(sidebar_access_key(link)) }
      section.merge(links: allowed_links) if allowed_links.any?
    end
  end

  def current_stakeholder
    @current_stakeholder ||= matching_stakeholder_record("stakeholder-master") || active_stakeholder_records("stakeholder-master").first
  end

  def current_stakeholder_profile
    @current_stakeholder_profile ||= matching_stakeholder_record("stakeholder-profile") || active_stakeholder_records("stakeholder-profile").first
  end

  def app_display_name
    @app_display_name ||= current_stakeholder&.data&.[]("stakeholder_name_in_english").presence ||
      current_stakeholder&.data&.[]("stakeholder_name").presence ||
      ENV.fetch("APP_NAME", "VRP")
  end

  def app_logo_path
    @app_logo_path ||= app_stakeholder_logo || "/icon.svg"
  end

  # The Stakeholder Name logo, or nil when none is configured. Used for the browser
  # favicon so it can cleanly fall back to the static icons when absent.
  def active_stakeholder_records(module_slug)
    return [] unless defined?(ModuleRecord) && ModuleEntry.table_exists?

    @active_stakeholder_records ||= {}
    return @active_stakeholder_records[module_slug] if @active_stakeholder_records.key?(module_slug)

    # A changed logo must appear on the next page, including imports that keep
    # updated_at unchanged. The small master revision keeps the existing local
    # cache without holding a previous favicon for its two-minute TTL.
    revision = ModuleRecordReadVersion.fetch(slugs: [module_slug]) do
      ModuleEntry.where(module_slug: module_slug)
        .pick(Arel.sql("MD5(COALESCE(STRING_AGG(id::text || ':' || xmin::text || ':' || ctid::text, ',' ORDER BY id), ''))"))
    end
    @active_stakeholder_records[module_slug] ||= branding_cache.fetch(
      ["active-stakeholder-records-v2", ModuleEntry.connection_pool.db_config.database, module_slug, revision], expires_in: 2.minutes
    ) do
      ModuleMirror.read_scope(module_slug)
        # This is called by every application layout. Keep the exact previous
        # definition of active, but have PostgreSQL discard inactive records
        # before Ruby materializes JSON payloads.
        .where(<<~SQL.squish)
          COALESCE(data::jsonb ->> 'status', '') = ''
          OR BTRIM(data::jsonb ->> 'status') = ''
          OR LOWER(data::jsonb ->> 'status') = 'active'
        SQL
        .order(updated_at: :desc)
        .to_a
    end
  end

  def matching_stakeholder_record(module_slug)
    @matching_stakeholder_records ||= {}
    return @matching_stakeholder_records[module_slug] if @matching_stakeholder_records.key?(module_slug)

    names = current_user_stakeholder_names
    return @matching_stakeholder_records[module_slug] = nil if names.blank?

    @matching_stakeholder_records[module_slug] = active_stakeholder_records(module_slug).detect do |record|
      names.any? { |stakeholder_name| stakeholder_record_matches?(record, stakeholder_name) }
    end
  end

  def current_user_stakeholder_names
    return @current_user_stakeholder_names if defined?(@current_user_stakeholder_names)

    username = current_app_user&.dig("username").to_s
    user_id = current_app_user&.dig("id")
    session_stakeholder = current_app_user&.dig("stakeholder")

    @current_user_stakeholder_names = branding_cache.fetch(
      ["current-user-stakeholder-names", user_id, username, session_stakeholder], expires_in: 2.minutes
    ) do
      current_user_stakeholder_names_uncached(username, user_id, session_stakeholder)
    end
  end

  def current_user_stakeholder_names_uncached(username, user_id, session_stakeholder)
    names = [session_stakeholder]

    # Signed out there is nothing to match on, and the two halves of the
    # condition below become "user_name = '' OR id IS NULL" - which no row can
    # satisfy, because user_name is required. The layout asks for this on every
    # page, so without the guard the login screen itself paid for a full scan of
    # the users table that could only ever answer nil. The legacy lookup below
    # has always been guarded the same way.
    if defined?(User) && User.table_exists? && (username.present? || user_id.present?)
      username_match = User.arel_table[:user_name].eq(username)
      id_match = User.arel_table[:id].eq(user_id)
      username_first = User.connection.quote(username)
      user = User.where(username_match.or(id_match))
        .order(Arel.sql("CASE WHEN user_name = #{username_first} THEN 0 ELSE 1 END"))
        .first
      names << user&.stakeholder
    end

    if defined?(ModuleRecord) && ModuleEntry.table_exists? && username.present?
      legacy_user = ModuleEntry
        .where(module_slug: "new-user")
        .where("data::jsonb ->> 'user_name' = ?", username)
        .order(updated_at: :desc)
        .first
      names << legacy_user&.data&.[]("stakeholder")
    end

    names.compact_blank.map { |name| name.to_s.strip }.uniq
  rescue ActiveRecord::StatementInvalid
    legacy_user = ModuleEntry
      .where(module_slug: "new-user")
      .order(updated_at: :desc)
      .detect { |record| record_data(record)["user_name"].to_s == username }
    names << legacy_user&.data&.[]("stakeholder")
    names.compact_blank.map { |name| name.to_s.strip }.uniq
  end

  def branding_cache
    # Tests must observe a just-saved branding/user record in the same example;
    # bypassing the process cache there keeps that contract exact.
    Rails.env.test? ? ActiveSupport::Cache::NullStore.new : BRANDING_MEMORY_CACHE
  end

  def stakeholder_record_matches?(record, stakeholder_name)
    normalized_stakeholder = normalize_stakeholder_name(stakeholder_name)
    return false if normalized_stakeholder.blank?

    data = record_data(record)
    values = [
      data["stakeholder_name_in_english"],
      data["stakeholder_name_in_hindi"],
      data["stakeholder_name"],
      data["profile_name"]
    ]

    values.compact.any? do |value|
      normalized_value = normalize_stakeholder_name(value)
      normalized_value == normalized_stakeholder ||
        normalized_value.split.include?(normalized_stakeholder) ||
        normalized_stakeholder.split.include?(normalized_value)
    end
  end

  def record_data(record)
    data = record.respond_to?(:data) ? record.data : nil
    data.is_a?(Hash) ? data : {}
  end

  def normalize_stakeholder_name(value)
    value.to_s.downcase.gsub(/[^a-z0-9]+/, " ").squish
  end
  def app_stakeholder_logo
    return @app_stakeholder_logo if defined?(@app_stakeholder_logo)

    @app_stakeholder_logo = matching_stakeholder_record("stakeholder-master")&.data&.[]("logo_upload").presence ||
      matching_stakeholder_record("stakeholder-profile")&.data&.[]("logo_upload").presence ||
      current_stakeholder&.data&.[]("logo_upload").presence ||
      current_stakeholder_profile&.data&.[]("logo_upload").presence
  end


end
