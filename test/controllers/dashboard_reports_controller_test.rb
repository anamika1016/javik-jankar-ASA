require "test_helper"

class DashboardReportsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @admin = User.create!(user_name: "report_admin", password: "secret", first_name: "Admin", user_type: "admin", status: "Active")
    @staff = User.create!(user_name: "report_agro", password: "secret", first_name: "Office", role: "Agronomist", office_name: "FCO-Bhawanipatna", user_type: "User", status: "Active")
    @cc = User.create!(user_name: "report_cc", password: "secret", first_name: "Assigned", last_name: "CC", role: "Cluster Incharge", office_name: "FCO-Bhawanipatna", user_type: "User", status: "Active")
    ModuleRecord.create!(module_slug: "access-control", data: { "sub_module_names" => ["Dashboard"], "can_view" => "Yes", "status" => "Active" })
    @mine = create_vrp("Office JJ", "FCO-C Bhawanipatna", "Assigned CC (Cluster Incharge)")
    @same_office = create_vrp("Other CC JJ", "FCO-C Bhawanipatna", "Other CC (Cluster Incharge)")
    @other = create_vrp("Outside JJ", "FCO-C New Office", "Other CC (Cluster Incharge)")
    @farmer = Afl.create!(fco_id: "995", fco: "Bhawanipatna", ics_id: "ics-a", ics_name: "ICS A", village_id: "v-a", village_name: "Village A", tracenet_no: "FARMER-A", farmer_name: "Assigned Farmer")
    @outside_farmer = Afl.create!(fco_id: "9999", fco: "New Office", ics_id: "ics-b", ics_name: "ICS B", village_id: "v-b", village_name: "Village B", tracenet_no: "FARMER-B", farmer_name: "Outside Farmer")
    @target = create_target(@mine, @farmer, "September", "Soil Preparation")
    create_target(@other, @outside_farmer, "October", "Outside Indicator")
    ModuleRecord.create!(module_slug: "other-target", data: {
      "jeevika_jankar_id" => @mine.id.to_s, "jeevika_jankar_name" => @mine.name,
      "fcoc_name" => @mine.fcoc, "month" => "September", "ics" => "ICS A",
      "training_topic" => "Legacy Main", "training_subject" => "Legacy Sub",
      "target" => "10", "achievement" => "4", "status" => "Active"
    })
  end

  test "legacy farmer FCO aliases retain their original first label in the dashboard picker" do
    ["Legacy Label Parity", "FCO-C Legacy Label Parity", "FCO-Legacy Label Parity", "Legacy Label Parity"].each do |name|
      ModuleRecord.create!(module_slug: "add-farmer-form", data: { "fco_name" => name })
    end
    login(@admin)
    get dashboard_path
    assert_response :success
    assert_select "#dash_fcoc option", text: "Legacy Label Parity", count: 1
    assert_select "#dash_fcoc option", text: "FCO-C Legacy Label Parity", count: 0
    assert_select "#dash_fcoc option", text: "FCO-Legacy Label Parity", count: 0
  end

  test "sub indicator options remain discoverable without current-month targets" do
    login(@staff)
    get dashboard_path
    assert_response :success
    assert_select "#dash_sub_activity option", text: "Soil Preparation"
    assert_select "#dash_fcoc option[selected]", text: "Bhawanipatna"
    assert_select "#dash_fcoc option", text: "Bhawanipatna", count: 1
  end

  test "ICS master and CC JJ boxes render outside training activity mode" do
    Afl.create!(farmer_name: "Unassigned", fco_id: "995", fco: "FCO-C Bhawanipatna", ics_name: "ICS Without Target")
    login(@admin)
    get dashboard_path, params: { month: "", main_activity: "Other Work" }
    assert_response :success
    assert_select "#dash_ics option", text: "ICS Without Target"
    assert_select "#other_major_work_indicator_boxes", text: /Main Major Work Indicator - Other/
    assert_select ".cc-jj-work-status", text: /CC and JJ Work Status/
    assert_select ".cc-jj-status-fco-name", text: "Bhawanipatna"
  end

  test "admin all-month mapped count and list include months beyond August" do
    c = calculator(@admin)
    count, = c.send(:farmer_training_mapped_farmer_count_and_popups, month_name: nil, fcoc_name: nil)
    rows = c.send(:farmer_training_participation_rows_from_sql, "mapped", month_name: nil, fcoc_name: nil)
    assert_equal 2, count
    assert_equal count, rows.size
    assert_equal [@farmer.id.to_s, @outside_farmer.id.to_s].sort, rows.map { |row| row[:farmer_id] }.sort
  end

  test "participation cache separates cluster filters for the same admin" do
    first = calculator(@admin)
    first.params = ActionController::Parameters.new(month: "", cluster_incharge: "Assigned CC")
    second = calculator(@admin)
    second.params = ActionController::Parameters.new(month: "", cluster_incharge: "Other CC")
    first_key = first.send(:training_participation_dashboard_counts_cache_key, month_name: nil, fcoc_name: nil)
    second_key = second.send(:training_participation_dashboard_counts_cache_key, month_name: nil, fcoc_name: nil)
    assert_not_nil first_key
    assert_not_equal first_key, second_key
  end

  test "mapped training API uses the same office and assigned JJ scope" do
    payload = ->(user) { { "id" => user.id, "record_type" => "User", "user_type" => user.user_type, "name" => user.full_name, "role" => user.role, "office_name" => user.office_name } }
    [@staff, @cc].each do |user|
      api = FarmerTargetApi.new(current_app_user: payload.call(user), module_slug: "training-form")
      assert_equal [@farmer.id.to_s], api.training_mappings.flat_map { |mapping| mapping[:farmers].map { |farmer| farmer[:id] } }.uniq
      forged = FarmerTargetApi.new(current_app_user: payload.call(user), module_slug: "training-form")
      assert_empty forged.training_mappings(fco_id: @outside_farmer.fco_id)
    end
    jj = FarmerTargetApi.new(current_app_user: { "record_type" => "Vrp", "id" => @mine.id }, module_slug: "training-form")
    assert_equal [@target.id.to_s], jj.training_mappings.map { |mapping| mapping[:target_mapping_id] }
  end

  test "new FCO with a missing AFL office label shows farmer participation and JJ boxes" do
    staff = User.create!(user_name: "shahdol_dashboard", password: "secret", first_name: "Office", role: "Agronomist", office_name: "FCO-Shahdol", user_type: "User", status: "Active")
    jj = create_vrp("Shahdol JJ", "FCO-Shahdol", "Shahdol CC")
    farmer = Afl.create!(fco_id: "451", fco: "NULL", ics_id: "ics-shahdol", ics_name: "ICS Shahdol", village_id: "v-shahdol", village_name: "Village Shahdol", tracenet_no: "SHAHDOL-1", farmer_name: "Shahdol Farmer")
    target = create_target(jj, farmer, DashboardDefaults.month, "Shahdol Activity")
    target.update!(fco_name: "Shahdol")
    ModuleRecord.create!(module_slug: "training-form", data: {
      "jeevika_jankar_id" => jj.id.to_s, "month" => DashboardDefaults.month,
      "main_activity" => "Farmers' Training", "sub_activity" => "Shahdol Activity", "main_activity_type" => "Training",
      "training_method" => "OPG Training", "selected_farmer_ids" => [farmer.id.to_s]
    })
    login(staff)
    get dashboard_path
    assert_response :success
    assert_select ".training-status-panel .training-participation-box.total > strong", text: "1"
    assert_select ".training-status-panel .training-participation-box.yellow > strong", text: "1"
    assert_select "#dashboard_summary_boxes .dashboard-summary-box", text: /Total Farmer Count\s+1/
    assert_select ".metric-card-group-title", text: "FCO-wise JJ Requirement"
    assert_select ".metric-card-group-title", text: "Gender Count"
    assert_select ".metric-card-group-item", text: /Shahdol Male\s+1/
    get farmer_training_participation_path, params: { training_month: DashboardDefaults.month, training_fcoc: "FCO-Shahdol", status: "unique" }
    assert_response :success
    assert_includes response.body, "Shahdol Farmer"
    refute_includes response.body, "Outside Farmer"
  end

  test "office aliases include every target ID and prefer AFL ID for office lookup" do
    create_target(@mine, @farmer, "September", "Alternate ID").update!(fco_id: "13", fco_name: "Bhawanipatna")
    DashboardFcoDirectory::Store.reset
    assert_equal "995", DashboardFcoDirectory.id_for("FCO-Bhawanipatna")
    assert_equal ["13", "995"], DashboardFcoDirectory.ids_for("Bhawanipatna").sort
    assert_equal 1, DashboardFcoDirectory.names.count("Bhawanipatna")
    assert_equal ["13", "995"], calculator(@staff).send(:training_fcoc_ids_from_param, "Bhawanipatna").sort
  end

  test "dashboard aggregate cache reuses reads and refreshes immediately after changes" do
    DashboardSqlCache::STORE.clear
    sql = "SELECT target_quantity FROM target_mappings WHERE id = #{@target.id}"
    queries = []
    ActiveSupport::Notifications.subscribed(->(*args) { queries << args.last[:sql] }, "sql.active_record") do
      first = DashboardSqlCache.new.select_all(sql)
      first.first["target_quantity"] = 999
      assert_equal 1, DashboardSqlCache.new.select_all(sql).first["target_quantity"].to_i
    end
    assert_equal 1, queries.count { |query| query == sql }
    @target.update!(target_quantity: 3)
    assert_equal 3, DashboardSqlCache.new.select_all(sql).first["target_quantity"].to_i
    assert_empty DashboardSqlCache.new.select_all("SELECT target_quantity FROM target_mappings WHERE id = -1")
  end

  test "dashboard cache revisions invalidate source changes without depending on their encoding" do
    cache = DashboardSqlCache.new
    statements = []
    revision = nil
    ActiveSupport::Notifications.subscribed(->(*args) { statements << args.last[:sql] }, "sql.active_record") do
      revision = cache.send(:revision)
    end

    assert revision.present?
    assert statements.any? { |sql| sql.include?("module_record_read_versions") || sql.include?("COUNT(*)") }

    previous_revision = revision
    row = ModuleEntry.create!(module_slug: "project-master", data: { "project_name" => "new source row" })
    assert_not_equal previous_revision, DashboardSqlCache.new.send(:revision)
    previous_revision = DashboardSqlCache.new.source_revision
    row.destroy!
    assert_not_equal previous_revision, DashboardSqlCache.new.source_revision
  end

  test "office JJ requirement and gender boxes stay visible when no JJ is mapped" do
    staff = User.create!(user_name: "empty_office_dashboard", password: "secret", first_name: "Office", role: "Agronomist", office_name: "FCO-Empty Office", user_type: "User", status: "Active")
    Afl.create!(fco_id: "452", fco: "Empty Office", farmer_name: "Office Farmer", tracenet_no: "EMPTY-1")
    login(staff)
    get dashboard_path
    assert_response :success
    assert_select ".metric-card-group-title", text: "FCO-wise JJ Requirement"
    assert_select ".metric-card-group-title", text: "Gender Count"
    assert_select ".metric-card-group-item", text: /Empty Office Male\s+0/
    refute_includes response.body, "Outside Farmer"
  end

  test "participation boxes and lists include legacy Training labels and exclude uncountable entries" do
    @target.update!(main_activity_name: "Farmers Training")
    training = ModuleRecord.create!(module_slug: "training-form", data: {
      "month" => "September", "main_activity" => "Farmers Training", "main_activity_type" => "Training",
      "jeevika_jankar_id" => @mine.id.to_s, "selected_farmer_ids" => [@farmer.id.to_s]
    })
    %w[Other Inactive Rejected Deleted].each do |state|
      data = training.data.deep_dup
      data["main_activity_type"] = "Other" if state == "Other"
      data["status"] = state if %w[Inactive Rejected].include?(state)
      data["deleted"] = "true" if state == "Deleted"
      ModuleRecord.create!(module_slug: "training-form", data: data)
    end
    ["Farmers Training", "Farmer Activity", "__common__"].each do |label|
      training.update!(data: training.data.merge("main_activity" => label))
      [@admin, @staff].each do |user|
        c = calculator(user)
        yellow, = c.send(:farmer_training_yellow_farmer_count_and_popups, month_name: "September", fcoc_name: "Bhawanipatna")
        green, = c.send(:farmer_training_green_farmer_count_and_popups, month_name: "September", fcoc_name: "Bhawanipatna")
        red, = c.send(:farmer_training_no_training_count_and_popups, month_name: "September", fcoc_name: "Bhawanipatna")
        assert_equal 1, yellow, "#{label}: valid training must appear for #{user.user_type}"
        assert_equal 0, green, "inactive/rejected/deleted/Other rows must not turn yellow into green"
        assert_equal 0, red, "legacy main labels must not leave a trained farmer pending"
        assert_equal yellow, c.send(:farmer_training_participation_rows_from_sql, "yellow", month_name: "September", fcoc_name: "Bhawanipatna").size
        assert_equal green, c.send(:farmer_training_participation_rows_from_sql, "green", month_name: "September", fcoc_name: "Bhawanipatna").size
        assert_equal red, c.send(:farmer_training_participation_rows_from_sql, "red", month_name: "September", fcoc_name: "Bhawanipatna").size
      end
    end
    second = ModuleRecord.create!(module_slug: "training-form", data: training.data.deep_dup)
    [@admin, @staff].each do |user|
      c = calculator(user)
      green, = c.send(:farmer_training_green_farmer_count_and_popups, month_name: "September", fcoc_name: "Bhawanipatna")
      yellow, = c.send(:farmer_training_yellow_farmer_count_and_popups, month_name: "September", fcoc_name: "Bhawanipatna")
      assert_equal 1, green
      assert_equal 0, yellow
      assert_equal green, c.send(:farmer_training_participation_rows_from_sql, "green", month_name: "September", fcoc_name: "Bhawanipatna").size
    end
    training.update!(data: training.data.merge("status" => "Inactive"))
    second.update!(data: second.data.merge("deleted" => "true"))
    [@admin, @staff].each do |user|
      c = calculator(user)
      red, = c.send(:farmer_training_no_training_count_and_popups, month_name: "September", fcoc_name: "Bhawanipatna")
      assert_equal 1, red
      assert_equal red, c.send(:farmer_training_participation_rows_from_sql, "red", month_name: "September", fcoc_name: "Bhawanipatna").size
    end
  end

  test "rendered participation partitions farmers despite an OPG record without farmer IDs" do
    yellow = @farmer
    green = Afl.create!(fco_id: "995", fco: "Bhawanipatna", farmer_name: "Repeat Farmer", tracenet_no: "REPEAT-1", ics_id: "ics-a", ics_name: "ICS A", village_id: "v-a", village_name: "Village A")
    red = Afl.create!(fco_id: "995", fco: "Bhawanipatna", farmer_name: "Pending Farmer", tracenet_no: "PENDING-1", ics_id: "ics-a", ics_name: "ICS A", village_id: "v-a", village_name: "Village A")
    [green, red].each { |farmer| create_target(@mine, farmer, "September", "Soil Preparation") }
    [yellow, green, green, nil].each do |farmer|
      ModuleRecord.create!(module_slug: "training-form", data: {
        "month" => "September", "main_activity" => "Farmers' Training", "main_activity_type" => "Training",
        "jeevika_jankar_id" => @mine.id.to_s, "training_method" => "General Training/Meeting",
        "selected_farmer_ids" => farmer ? [farmer.id.to_s] : nil
      })
    end
    [@admin, @staff].each do |user|
      login(user)
      get dashboard_path, params: { month: "September", fcoc: "Bhawanipatna" }
      assert_response :success
      assert_select ".training-status-panel .training-participation-box.total > strong", text: "3"
      %w[red yellow green].each do |status|
        assert_select ".training-status-panel .training-participation-box.#{status} > strong", text: "1"
      end
      assert_select "#demonstration_method_boxes .demonstration-metric-achievement > strong", text: "4"
    end
  end

  def create_vrp(name, office, cluster)
    Vrp.create!(name: name, father_husband_name: "F", gender: :male,
      date_of_birth: Date.new(1990, 1, 1), date_of_joining: Date.current,
      aadhar_no: "123456789012", account_no: "1234567890", bank_name: "B", branch: "Br",
      ifsc_code: "TEST0123456", address: "A", mobile_no: "9876543210",
      email: "#{SecureRandom.hex(4)}@example.com", experience_in_years: 1,
      office_detail_id: 0, to_office_detail_id: 0, vrp_type_ids: [1], gram_panchayat_ids: [1], village_ids: [1],
      is_active: true, is_deleted: false, status: 55, password: "secret", fcoc: office, cluster_incharge: cluster)
  end

  def create_target(vrp, farmer, month, activity)
    TargetMapping.create!(vrp: vrp, fco_id: farmer.fco_id, fco_name: farmer.fco,
      ics_id: farmer.ics_id, ics_name: farmer.ics_name, village_id: farmer.village_id,
      village_name: farmer.village_name, month_name: month, main_activity_name: "Farmers' Training",
      activity_name: activity, target_quantity: 1, afl_ids: [farmer.id], week_wise_opg_target: 2, opg_training_target: 2)
  end

  def xlsx_text
    result = nil
    Zip::File.open_buffer(response.body) do |zip|
      result = zip.glob("xl/worksheets/*.xml").map { |entry| entry.get_input_stream.read }.join(" ")
    end
    result
  end

  def login(user)
    post login_path, params: { login: user.user_name, password: "secret" }
  end

  def calculator(user)
    controller = DashboardReportsController.new
    controller.define_singleton_method(:current_app_user) do
      { "id" => user.id, "record_type" => "User", "user_type" => user.user_type, "role" => user.role,
        "name" => user.full_name, "office_name" => user.office_name }
    end
    controller.params = ActionController::Parameters.new(month: "")
    controller
  end

  test "admin includes every AFL office and all-month main and sub indicators" do
    login(@admin)
    get dashboard_path, params: { month: "" }
    assert_response :success
    assert_select "#dash_fcoc option", text: /New Office/
    assert_select "#dash_sub_activity option", text: "Soil Preparation"
    assert_select "#dash_ics option", text: "ICS A"
    assert_select "#dash_ics option", text: "ICS B"
    assert_select "#dashboard_summary_boxes .dashboard-summary-box", text: /Total Mapped Sub-Activities\s+2/
  end

  test "office scope covers every JJ in posting and rejects another office even with forged filter" do
    c = calculator(@staff)
    assert_equal [@mine.id, @same_office.id].sort, c.send(:dashboard_visible_vrp_ids).sort
    assert_equal [@farmer.id], c.send(:dashboard_visible_farmer_scope).pluck(:id)
    login(@staff)
    get demonstration_method_list_path, params: { month: "", fcoc: "New Office" }
    assert_response :success
    refute_includes response.body, "Outside JJ"
  end

  test "CC scope excludes JJs of another CC in the same office" do
    c = calculator(@cc)
    assert_equal [@mine.id], c.send(:dashboard_visible_vrp_ids)
    assert_equal [@target.id], c.send(:dashboard_visible_target_scope).pluck(:id)
    assert_equal [@farmer.id], c.send(:dashboard_visible_farmer_scope).pluck(:id)
  end

  test "other indicator HTML and Excel restore ICS and legacy sub indicator for selected month" do
    login(@staff)
    get other_indicator_list_path, params: { month: "September" }
    assert_response :success
    assert_includes response.body, "Legacy Sub"
    assert_includes response.body, "ICS A"
    get other_indicator_list_path, params: { month: "October" }
    assert_response :success
    refute_includes response.body, "Legacy Sub"
    get other_indicator_list_path(format: :xlsx), params: { month: "September" }
    assert_response :success
    assert_equal XlsxExporter::MIME_TYPE, response.media_type
    assert_includes xlsx_text, "Legacy Sub"
    assert_includes xlsx_text, "ICS A"
  end

  test "demonstration list and export preserve all months and dynamic office scope" do
    login(@admin)
    get demonstration_method_list_path, params: { month: "" }
    assert_response :success
    assert_includes response.body, "Outside JJ"
    assert_select "table[data-paginated-table]"
    get demonstration_method_list_path(format: :xlsx), params: { month: "" }
    assert_response :success
    assert_equal XlsxExporter::MIME_TYPE, response.media_type
    assert_includes xlsx_text, "General Training/Meeting Target"
  end

  test "participation list searches across the full authorized population" do
    login(@admin)
    get farmer_training_participation_path, params: { training_month: "all", status: "red", search: "Outside Farmer" }
    assert_response :success
    assert_includes response.body, "Outside Farmer"
    refute_includes response.body, "Assigned Farmer"
    get farmer_training_participation_path(format: :xlsx), params: { training_month: "all", status: "red", search: "Outside Farmer" }
    assert_response :success
    assert_includes xlsx_text, "Outside Farmer"
    refute_includes xlsx_text, "Assigned Farmer"
  end
  test "summary lists and exports share office scope and selected month" do
    login(@staff)
    get dashboard_report_list_path("farmers"), params: { month: "" }
    assert_response :success
    assert_includes response.body, "Assigned Farmer"
    refute_includes response.body, "Outside Farmer"
    get dashboard_report_list_path("sub-indicators"), params: { month: "September" }
    assert_response :success
    assert_includes response.body, "Soil Preparation"
    refute_includes response.body, "Outside Indicator"
    get dashboard_report_list_path("sub-indicators", format: :xlsx), params: { month: "September" }
    assert_response :success
    assert_includes xlsx_text, "Soil Preparation"
    refute_includes xlsx_text, "Outside Indicator"
  end

  test "mapped farmer SQL list shows server pagination and exports all matching pages" do
    24.times do |index|
      farmer = Afl.create!(fco_id: "995", fco: "Bhawanipatna", ics_id: "ics-a", ics_name: "ICS A",
        village_id: "v-a", village_name: "Village A", tracenet_no: "PAGE-#{index}", farmer_name: "PAGE FARMER #{index}")
      @target.afl_ids = (Array(@target.afl_ids) + [farmer.id.to_s]).uniq
    end
    @target.save!
    login(@admin)
    get farmer_training_participation_path, params: { status: "unique", training_month: "September" }
    assert_response :success
    assert_includes response.body, "Next"
    get farmer_training_participation_path, params: { status: "unique", training_month: "September", page: 2 }
    assert_response :success
    assert_includes response.body, "Previous"
    get farmer_training_participation_path(format: :xlsx), params: { status: "unique", training_month: "September", page: 2 }
    assert_response :success
    assert_includes xlsx_text, "PAGE FARMER 0"
    assert_includes xlsx_text, "PAGE FARMER 23"
  end

  test "CC status lists and exports only contain assigned JJs" do
    @target.update!(cc_target: 2)
    login(@cc)
    [cc_jj_work_status_list_path, cc_target_status_list_path].each do |path|
      get path, params: { month: "" }
      assert_response :success
      refute_includes response.body, "Outside JJ"
      refute_includes response.body, "Other CC JJ"
      get path, params: { month: "", format: :xlsx }
      assert_response :success
      assert_equal XlsxExporter::MIME_TYPE, response.media_type
      refute_includes xlsx_text, "Outside JJ"
    end
  end

  test "CC summary counts and farmer lists exclude unmapped farmers of the same office" do
    Afl.create!(fco_id: "995", fco: "Bhawanipatna", ics_id: "ics-private", ics_name: "Unassigned ICS",
      village_id: "v-private", village_name: "Unassigned Village", tracenet_no: "UNASSIGNED", farmer_name: "Unassigned Farmer")
    c = calculator(@cc)
    assert_equal 1, c.send(:dashboard_total_afl_farmer_count)
    assert_equal 1, c.send(:dashboard_total_afl_ics_count)
    login(@cc)
    get dashboard_report_list_path("farmers"), params: { month: "" }
    assert_response :success
    refute_includes response.body, "Unassigned Farmer"
    get dashboard_path, params: { month: "" }
    assert_response :success
    refute_includes response.body, "Unassigned ICS"
  end

  test "demonstration all months adds monthly targets and attributes office-entered sessions to JJ" do
    create_target(@mine, @farmer, "October", "Soil Preparation")
    ModuleRecord.create!(module_slug: "training-form", data: {
      "month" => "September", "vrp_id" => @mine.id.to_s, "created_by_id" => @staff.id.to_s,
      "created_by_record_type" => "User", "training_method" => "General Training/Meeting",
      "selected_farmer_ids" => [@farmer.id.to_s], "main_activity" => "Farmers' Training", "main_activity_type" => "Training"
    })
    c = calculator(@staff)
    report = DashboardDemonstrationMethodReport.new(targets: c.send(:dashboard_target_mappings), month: "")
    assert_equal "4 / 1", report.rows.first["OPG Target / Done"]
    assert_equal "4 / 1", report.rows.first["General Training/Meeting"]
    assert_equal 4, report.summary.sum { |row| row["OPG Target"].to_i }
    assert_equal 1, report.summary.sum { |row| row["General Training/Meeting Done"].to_i }
  end

  test "admin cluster filter narrows every farmer summary and its list" do
    login(@admin)
    get dashboard_report_list_path("farmers"), params: { month: "", cluster_incharge: "Assigned CC" }
    assert_response :success
    assert_includes response.body, "Assigned Farmer"
    refute_includes response.body, "Outside Farmer"
    get dashboard_path, params: { month: "", cluster_incharge: "Assigned CC" }
    assert_response :success
    assert_select "#dashboard_summary_boxes .dashboard-summary-box", text: /Total Farmer Count\s+1/
  end

  test "CC and JJ status links preserve their office and status in list and export" do
    login(@admin)
    get dashboard_path, params: { month: "" }
    assert_response :success
    assert_select ".cc-jj-status-fco-row a[href*='fcoc=995'][href*='work_status=Red']"
    get cc_jj_work_status_list_path, params: { month: "", fcoc: "995", work_status: "Red" }
    assert_response :success
    refute_includes response.body, "Outside JJ"
    get cc_jj_work_status_list_path(format: :xlsx), params: { month: "", fcoc: "995", work_status: "Red" }
    assert_response :success
    refute_includes xlsx_text, "Outside JJ"
  end

  test "FCO active JJ records are batch loaded once without changing aliases or empty results" do
    controller = calculator(@admin)
    population = [@mine, @same_office, @other]
    queries = []
    subscriber = lambda do |_name, _start, _finish, _id, payload|
      sql = payload[:sql].to_s
      queries << sql if sql.include?("target_mappings") && sql.match?(/SELECT DISTINCT.*vrp_id/im)
    end

    ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
      3.times do
        controller.send(
          :preload_dashboard_fco_active_vrp_records,
          ["Bhawanipatna", "995", "New Office", "Absent"],
          nil,
          population
        )
      end

      3.times do
        assert_equal [@mine.id], controller.send(:dashboard_fco_active_vrp_records, "Bhawanipatna", nil, population).map(&:id)
        assert_equal [@mine.id], controller.send(:dashboard_fco_active_vrp_records, "995", nil, population).map(&:id)
        assert_equal [@other.id], controller.send(:dashboard_fco_active_vrp_records, "New Office", nil, population).map(&:id)
        assert_empty controller.send(:dashboard_fco_active_vrp_records, "Absent", nil, population)
      end
    end

    assert_equal 1, queries.size
  end

end
