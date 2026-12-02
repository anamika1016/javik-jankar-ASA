# RAILS_ENV=test bundle exec rails runner script/application_page_performance_audit.rb
# Audits every registered module and menu page, first and repeat, for three roles.
# Synthetic fixtures are rolled back; external HTTP is disabled. This is not production latency.
require "net/http"
require "nokogiri"
abort "Use an isolated test database" unless Rails.env.test?
Net::HTTP.prepend(Module.new do
  private

  def connect
    raise SocketError, "External HTTP disabled for role performance audit"
  end
end)

# Optional same-fixture UI comparison against the pre-optimization readers.
# Run separately from unpaired timing measurements because the baseline warms caches.
if ENV["PAGE_AUDIT_COMPARE"] == "1"
  require "open3"
  [[ModulesController, "app/controllers/modules_controller.rb", :static_field_options],
   [ApplicationHelper, "app/helpers/application_helper.rb", :active_stakeholder_records]].each do |target, path, name|
    source, status = Open3.capture2("git", "show", "HEAD:#{path}")
    raise "Missing baseline source: #{path}" unless status.success?
    first = source.index("  def #{name}(") || source.index("  def #{name}\n")
    raise "Missing baseline method: #{name}" unless first
    last = source.index("\n  def ", first + 1)
    legacy = Module.new
    legacy.module_eval(source[first...last], path)
    original = legacy.instance_method(name)
    wrapper = Module.new
    wrapper.define_method(name) do |*args, **kwargs, &block|
      if Thread.current[:application_page_baseline]
        original.bind_call(self, *args, **kwargs, &block)
      else
        super(*args, **kwargs, &block)
      end
    end
    target.prepend(wrapper)
  end
end

def page_ui_snapshot(response)
  document = Nokogiri::HTML(response.body)
  root = document.at_css(".module-page") || document.at_css("main") || document.at_css("body")
  return { status: response.status, location: response.location } unless root
  root.css('script, style, input[name="authenticity_token"], meta[name="csrf-token"]').remove
  { status: response.status, location: response.location, text: root.text.squish,
    controls: root.css("input, select, textarea").map do |node|
      [node.name, node["name"], node["type"], node["value"], node["checked"], node["disabled"],
       node.name == "select" ? node.css("option").map { |option| [option["value"], option.text, option["selected"]] } : nil]
    end,
    links: root.css("a[href]").map { |node| [node["href"], node.text.strip] } }
end

report = { environment: Rails.env, external_http: false, ui_comparison: ENV["PAGE_AUDIT_COMPARE"] == "1", requests: [] }

def audit_request(session, report, role, path, params: {}, headers: {})
  if ENV["PAGE_AUDIT_COMPARE"] == "1"
    begin
      Thread.current[:application_page_baseline] = true
      session.get(path, params: params, headers: headers)
      baseline = page_ui_snapshot(session.response)
    ensure
      Thread.current[:application_page_baseline] = nil
    end
  end
  queries = 0
  db_ms = 0.0
  fingerprints = Hash.new(0)
  callback = lambda do |*args|
    event = ActiveSupport::Notifications::Event.new(*args)
    next if %w[SCHEMA TRANSACTION].include?(event.payload[:name]) || event.payload[:cached]
    if event.payload[:sql].match?(/\ASELECT/i)
      fingerprint = event.payload[:sql].gsub(/'(?:''|[^'])*'/, "?").gsub(/\$\d+/, "?").gsub(/\s+/, " ")
      fingerprints[fingerprint] += 1
    end
    queries += 1
    db_ms += event.duration
  end
  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  allocated = GC.stat(:total_allocated_objects)
  ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
    session.get(path, params: params, headers: headers)
  end
  report[:requests] << { role: role, path: path, pass: report[:current_pass], repeated_sql: fingerprints.select { |_sql, count| count > 1 }, status: session.response.status,
    ms: ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round(2),
    db_ms: db_ms.round(2), queries: queries, allocations: GC.stat(:total_allocated_objects) - allocated,
    bytes: session.response.body.bytesize }
  if baseline
    actual = page_ui_snapshot(session.response)
    report[:requests].last[:ui_equal] = baseline == actual
    report[:requests].last[:ui_differences] = baseline.keys.reject { |key| baseline[key] == actual[key] }
  end
rescue StandardError => error
  report[:requests] << { role: role, path: path, pass: report[:current_pass], error: "#{error.class}: #{error.message.lines.first.to_s.strip}" }
end

ActiveRecord::Base.transaction do
  admin = User.create!(user_name: "role_audit_admin", password: "audit-secret", first_name: "Audit",
    user_type: "admin", status: "Active", role: "Admin")
  staff = User.create!(user_name: "role_audit_staff", password: "audit-secret", first_name: "Audit Staff",
    user_type: "User", status: "Active", role: "Agronomist", office_name: "FCO-Role Audit")
  type = VrpType.create!(type_name: "Role Audit JJ")
  vrp = Vrp.new(name: "Role Audit JJ", user_name: "role_audit_jj", password: "audit-secret",
    father_husband_name: "Audit", gender: 1, date_of_birth: Date.new(1990, 1, 1), date_of_joining: Date.current,
    aadhar_no: "123456789012", account_no: "123", bank_name: "Audit", branch: "Audit", ifsc_code: "TEST0123456",
    address: "Audit", mobile_no: "9876543210", email: "role-audit@example.test", experience_in_years: 1,
    office_detail_id: 0, to_office_detail_id: 0, fcoc: "FCO-Role Audit", vrp_type_ids: [type.id],
    village_ids: ["audit-village"], gram_panchayat_ids: ["audit-gp"], status: 55,
    agreement_accepted_at: Time.current, agreement_signature_data: "data:image/png;base64," + "x" * 100_000)
  vrp.save!(validate: false)
  labels = ["Training Form", "Training Form List", "Other Target", "Other Target List",
    "Other Target with Farmer", "Other Target with Farmer List", "Dashboard", "Bill Process", "Bill List",
    "Payment List", "Completed Payment List"]
  ModuleRecord.create!(module_slug: "access-control", data: { "sub_module_names" => labels,
    "jeevika_jankar_type" => type.type_name, "can_view" => "Yes", "status" => "Active" })
  farmers = 30.times.map do |i|
    Afl.create!(farmer_name: "Role Audit Farmer #{i}", fco_id: "audit", fco: "Role Audit",
      ics_id: "audit-ics", ics_name: "Audit ICS", village_id: "audit-village", village_name: "Audit Village")
  end
  targets = 30.times.map do |i|
    TargetMapping.create!(vrp: vrp, fco_id: "audit", fco_name: "Role Audit", ics_id: "audit-ics",
      ics_name: "Audit ICS", village_id: "audit-village", village_name: "Audit Village",
      month_name: "October", main_activity_name: "Farmers' Training", activity_name: "Topic #{i}",
      target_quantity: 1, farmer_count: 1, afl_ids: [farmers[i].id], completion_date: Date.new(2026, 10, 31))
  end
  training_records = targets.first(15).each_with_index.map do |target, i|
    ModuleRecord.create!(module_slug: "training-form", data: { "month" => "October", "status" => "Active",
      "target_mapping_id" => target.id.to_s, "selected_farmer_ids" => [farmers[i].id.to_s],
      "main_activity" => target.main_activity_name, "sub_activity" => target.activity_name,
      "training_date" => "2026-10-02", "vrp_id" => vrp.id.to_s,
      "created_by_type" => "Vrp", "created_by_id" => vrp.id.to_s })
  end
  detail_data = { "target_mapping_id" => targets.first.id.to_s, "month" => "October", "status" => "Active",
    "jeevika_jankar_id" => vrp.id.to_s, "jeevika_jankar_name" => vrp.name,
    "ics" => "Audit ICS", "village" => "Audit Village", "main_activity" => "Farmers' Training",
    "sub_activity" => "Topic 0", "achievement" => "1", "selected_farmer_ids" => [farmers.first.id.to_s],
    "created_by_type" => "Vrp", "created_by_id" => vrp.id.to_s }
  detail_ids = %w[seed-distribution-target papl360-target other-target other-target-with-farmer add-farmer-form]
    .to_h { |slug| [slug, ModuleRecord.create!(module_slug: slug, data: detail_data).id] }
  bill = ModuleRecord.create!(module_slug: "jeevika-jankar-bill-process", data: {
    "select_vrp" => vrp.id.to_s, "select_vrp_name" => vrp.name, "bill_month" => "October",
    "financial_year" => "2026-27", "status" => "Final Approved", "grand_total" => "5000.00",
    "bill_items" => [{ "target_mapping_id" => targets.first.id.to_s, "vrp_id" => vrp.id.to_s,
      "main_activity" => "Farmers' Training", "activity" => "Topic 0", "assigned_count" => 1,
      "achievement_count" => 1, "total_amount" => "5000.00" }],
    "created_by_type" => "Vrp", "created_by_id" => vrp.id.to_s })
  old_pages = %w[/dashboard /target_mappings /modules/training-form /modules/training-form-list
    /modules/other-target /modules/other-target-list /modules/other-target-with-farmer
    /modules/other-target-with-farmer-list /modules/lg-directory-list /modules/jeevika-jankar-bill-process
    /modules/jeevika-jankar-bill-list /modules/jeevika-jankar-payment-list
    /modules/jeevika-jankar-completed-payment-list]
  helpers = Rails.application.routes.url_helpers
  menu_paths = ApplicationHelper::SIDEBAR_SECTIONS.flat_map { |section| section[:links] }.filter_map do |_label, kind, target|
    kind == :module ? helpers.module_path(target) : helpers.public_send(target)
  rescue NoMethodError, ArgumentError
    nil
  end
  pages = (old_pages + menu_paths + ModulesController::MODULES.keys.map { |slug| helpers.module_path(slug) }).uniq
  { admin: admin, staff: staff, jj: vrp }.each do |role, user|
    session = ActionDispatch::Integration::Session.new(Rails.application)
    session.post("/login", params: { login: user.user_name, password: "audit-secret" })
    raise "#{role} login failed" unless session.response.redirect? && session.response.location.end_with?("/dashboard")
    session.get("/dashboard") if ENV["PAGE_AUDIT_COMPARE"] == "1" # consume login flash
    2.times do |pass|
      pages.each do |path|
        report[:current_pass] = pass.zero? ? "first" : "repeat"
        audit_request(session, report, role, path, params: { training_month: "October" })
      end
    end
    if role == :admin
      ["/vrps/#{vrp.id}", "/vrps/#{vrp.id}/edit", "/users/#{admin.id}/edit", "/target_mappings/list"].each do |path|
        audit_request(session, report, role, path)
      end
    end
    if role == :jj
      %w[assigned_farmers assigned_target mapped_villages pending_target achieved_target main_activities sub_activities].each do |key|
        audit_request(session, report, role, "/dashboard/vrp-list/#{key}", params: { training_month: "October" })
      end
    end

  end
  report[:fixtures] = { jjs: 1, targets: 30, farmers: 30, training_records: 15,
    activity_records: 5, bills: 1, signature_bytes: 100_022 }
  raise ActiveRecord::Rollback
end
report.delete(:current_pass)
puts JSON.pretty_generate(report)
