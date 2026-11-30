class VrpsController < ApplicationController
  include RequestLabelMatchCache
  helper_method :blank_display, :module_record_label, :module_record_labels, :vrp_detail_hierarchy_label,
                :vrp_detail_location_label, :vrp_saved_gp_names, :vrp_saved_village_names, :vrp_type_labels,
                :approval_step_closed?, :closing_approval_history, :mapped_office_name?,
                :admin_user?, :vrp_location_browser_attribute

  APPROVAL_REGISTRATION_MODULES = ["Farmer Registration", "VRP Registration", "Jeevika Jankar Registration"].freeze
  LOCATION_HIERARCHY_MODULE_SLUGS = %w[
    state-master district-master block-master gram-panchayat-master village-master lg-directory-list
  ].freeze
  VrpLocationRecord = Struct.new(:id, :data)
  # Production Rails.cache is backed by the same database that serves these
  # forms.  Keeping this read-mostly catalogue in-process removes a cache-table
  # query from every VRP new/edit request.  Its key contains a database row
  # revision, so creates, edits, imports and deletes still take effect on the
  # very next request.
  # Retain the escaped catalogue alongside projected rows and label lists.
  VRP_LOCATION_MEMORY_CACHE = ImmutableCatalogueStore.new(size: 64.megabytes)
  LOCATION_OPTION_DATA_KEYS = %w[
    deleted is_deleted discarded status
    state_name state state_code state_id
    district_name district district_code district_id
    block_name block cd_block_name block_code cd_block_code block_id
    gram_panchayat_name gram_panchayat gp_name gram_name name
    gp_code gram_code gram_panchayat_code gram_panchayat_id
    village_name village village_code village_id
  ].freeze

  before_action :set_form_dependencies, only: [:new, :create]
  before_action :set_edit_dependencies, only: [:edit, :update]

  def vrp_transfer_by_names
    @vrp_transfer_by_names ||= (ModuleMirror.relation_for("jeevika-jankar-transfer") || ModuleEntry.where(module_slug: "jeevika-jankar-transfer"))
      .order(updated_at: :desc, id: :desc).each_with_object({}) do |record, names|
        data = record.data
        next if %w[deleted is_deleted discarded].any? { |key| %w[1 true yes deleted].include?(data[key].to_s.downcase) }
        next unless data["status"].blank? || data["status"].to_s.casecmp("Active").zero?

        Array(data["jeevika_jankar_names"]).each do |label|
          id = label.to_s[/-\s*(\d+)\s*\z/, 1]
          next unless id && !names.key?(id)

          names[id] = data["user_name"].to_s.sub(/\s*\([^)]*\)\s*\z/, "").strip.presence || "-"
        end
      end
  end

  def index
    # The list never renders the agreement signature itself.  On an admin
    # session visible_vrps is the full relation, so loading that image/blob for
    # every Jeevika Jankar turns an ordinary table visit into a large database
    # transfer and unnecessary Ruby allocations.  Detail/agreement pages still
    # fetch the signature explicitly where it is used.
    visible = visible_vrps
    vrps = (visible.is_a?(ActiveRecord::Relation) ? visible.without_agreement_signature : visible).to_a
    if params[:target_assignment] == "unassigned"
      assigned_vrp_ids = TargetMapping.where(vrp_id: vrps.map(&:id)).distinct.pluck(:vrp_id)
      vrps = vrps.reject { |vrp| assigned_vrp_ids.include?(vrp.id) }
    end
    if params[:activity_assignment] == "unassigned"
      activity_assigned_vrp_ids = TargetMapping
        .where(vrp_id: vrps.map(&:id))
        .where("COALESCE(main_activity_name, '') <> '' OR COALESCE(activity_name, '') <> ''")
        .distinct
        .pluck(:vrp_id)
      vrps = vrps.reject { |vrp| activity_assigned_vrp_ids.include?(vrp.id) }
    end
    if params[:fcoc].present?
      selected_fcoc = params[:fcoc].to_s.downcase
      vrps = vrps.select { |vrp| vrp.fcoc.to_s.downcase.include?(selected_fcoc) }
    end
    ActiveRecord::Associations::Preloader.new(records: vrps, associations: :vrp_bank_master).call
    preload_registered_by_users!(vrps)

    @data = vrps.map do |vrp|
      {
        id: vrp.id,
        user_name: vrp.user_name,
        status: vrp.status,
        name: vrp.name,
        father_husband_name: vrp.father_husband_name,
        gender: vrp.gender,
        date_of_birth: vrp.date_of_birth&.strftime("%d-%m-%Y"),
        date_of_joining: vrp.date_of_joining&.strftime("%d-%m-%Y"),
        aadhar_no: vrp.aadhar_no.to_s.gsub(/\d(?=\d{4})/, "x"),
        account_no: vrp.account_no,
        ifsc_code: vrp.ifsc_code,
        bank_name: vrp.bank_name.presence || vrp.vrp_bank_master&.name,
        address: vrp.address,
        mobile_no: vrp.mobile_no,
        email: vrp.email,
        fcoc: vrp.fcoc,
        to_name: vrp.to_name,
        registered_by: registered_by_name(vrp),
        transfer_by: vrp_transfer_by_names[vrp.id.to_s].presence || "-",
        mapped_cluster_name: vrp.cluster_incharge.presence || "-",
        status_label: vrp_status_label(vrp),
        is_active: vrp.is_active,
        active_status_changed_by: vrp_active_status_history[vrp.id.to_s]&.data&.[]("action_by").presence || "-",
        active_status_changed_at: status_history_time(vrp_active_status_history[vrp.id.to_s])
      }
    end
  end

  def new
    @vrp = Vrp.new
    @vrp.build_vrp_profile
  end

  def create
    @vrp = Vrp.new(vrp_params)
    @vrp.created_by_id = current_app_user_id if @vrp.respond_to?(:created_by_id=)
    @vrp.created_by_type = current_app_user&.dig("record_type") if @vrp.respond_to?(:created_by_type=)
    @vrp.status = 10 if @vrp.respond_to?(:status=)
    apply_current_identity_to_vrp(@vrp)

    unless vrp_password_confirmed?(@vrp)
      @vrp.build_vrp_profile unless @vrp.vrp_profile
      @vrp.errors.add(:password, "and Confirm Password must match")
      render :new, status: :unprocessable_entity
      return
    end

    if @vrp.save
      redirect_to vrps_path, notice: "Jeevika JankaR registration successfully."
    else
      @vrp.build_vrp_profile unless @vrp.vrp_profile
      render :new, status: :unprocessable_entity
    end
  end

  def edit; end

  def update
    unless vrp_password_confirmed?(@vrp)
      @vrp.errors.add(:password, "and Confirm Password must match")
      render :edit, status: :unprocessable_entity
      return
    end

    if @vrp.update(vrp_update_params)
      redirect_to vrps_path, status: :see_other, notice: "Jeevika JankaR updated successfully."
    else
      @vrp.build_vrp_profile unless @vrp.vrp_profile
      set_form_dependencies
      render :edit, status: :unprocessable_entity
    end
  end

  def show
    # approval_queue is column-narrowed, so the match is reloaded in full before
    # the detail page reads bank, address and attachment fields off it.
    if current_app_user.blank? || admin_user?
      # Admin visibility already includes every JJ. Fetch just this detail
      # instead of instantiating the full list and scanning approval queues.
      @vrp = Vrp.find_by(id: params[:id].to_i)
    else
      match = (visible_vrps.to_a + approval_queue).uniq.find { |vrp| vrp.id == params[:id].to_i }
      @vrp = match && Vrp.find_by(id: match.id)
    end
    if @vrp
      @can_approve = current_user_can_approve?(@vrp)
      @approval_history = approval_history_for(@vrp)
      @approval_steps = approval_steps_for(@vrp)
      @current_approval_step = current_approval_step(@vrp)
      @status_label = vrp_status_label(@vrp)
      return
    end

    redirect_to vrps_path, alert: "Jeevika JankaR record not found."
  end

  def destroy
    @vrp = find_manageable_vrp(params[:id])

    unless @vrp
      # The Delete button follows redirects and reads a 200 as success, so a
      # redirect here looked like the delete worked while the row stayed put.
      message = "Jeevika JankaR record not found."
      respond_to do |format|
        format.json { render json: { error: message }, status: :not_found }
        format.any { render plain: message, status: :not_found }
      end
      return
    end

    @vrp.update_columns(is_deleted: true, updated_at: Time.current)
    respond_to do |format|
      format.json { render json: { ok: true } }
      format.any { redirect_to vrps_path, status: :see_other, notice: "Jeevika JankaR deleted successfully." }
    end
  end

  def set_active
    @vrp = find_manageable_vrp(params[:id])

    unless @vrp
      redirect_to vrps_path, status: :see_other, alert: "Jeevika JankaR record not found."
      return
    end

    active = ActiveModel::Type::Boolean.new.cast(params[:active])
    update_vrp_active_status!(@vrp, active)
    redirect_to vrps_path, status: :see_other, notice: "Jeevika JankaR marked #{active ? "active" : "inactive"}."
  end

  def bulk_set_active
    ids = Array(params[:ids]).map(&:to_i).reject(&:zero?)
    active = ActiveModel::Type::Boolean.new.cast(params[:active])

    manageable_ids = manageable_vrps.map(&:id)
    vrps = Vrp.where(id: ids & manageable_ids).to_a
    Vrp.transaction { vrps.each { |vrp| update_vrp_active_status!(vrp, active) } }

    render json: { success: true, updated: vrps.size }
  end

  def approvals
    preload_approval_lookup_data!
    @approval_rows = approval_queue.map do |vrp|
      step = approval_display_step(vrp)
      {
        vrp: vrp,
        approval_level: step&.data&.[]("approval_level").presence || "Approval",
        approver: step&.data&.[]("approver_approved_by").presence || "-",
        status_label: vrp_status_label(vrp),
        can_act: current_user_can_approve?(vrp)
      }
    end
  end

  def send_for_approval
    vrp = own_vrps.find_by(id: params[:id])

    unless vrp
      respond_to do |format|
        format.json { render json: { message: "Jeevika Jankar record not found." }, status: :not_found }
        format.html { redirect_to vrps_path, status: :see_other, alert: "Jeevika JankaR record not found." }
      end
      return
    end

    steps = approval_steps_for(vrp)
    first_step = steps.first

    unless first_step
      respond_to do |format|
        format.json { render json: { message: "Approval channel is not configured for your role." }, status: :unprocessable_entity }
        format.html { redirect_to vrps_path, status: :see_other, alert: "Approval channel is not configured for your role." }
      end
      return
    end

    if approval_sent?(vrp) || [31, 32, 55].include?(vrp.status.to_i)
      respond_to do |format|
        format.json { render json: { message: "This Jeevika Jankar is already in approval process." }, status: :unprocessable_entity }
        format.html { redirect_to vrps_path, status: :see_other, alert: "This Jeevika JankaR is already in approval process." }
      end
      return
    end

    update_vrp_status!(vrp, 25)
    log_approval_history(vrp, first_step, "Sent for Approval", "Pending at #{approval_approver_name(first_step)}")

    message = "Jeevika Jankar sent for approval. Pending at #{approval_approver_name(first_step)}."
    respond_to do |format|
      format.json do
        render json: {
          id: vrp.id,
          message: message,
          status_label: vrp_status_label(vrp),
          status_class: vrp_status_class(vrp)
        }
      end
      format.html { redirect_to vrps_path, status: :see_other, notice: message }
    end
  end

  def approve
    vrp = approvable_vrps.find { |record| record.id == params[:id].to_i }

    unless vrp
      redirect_to approvals_vrps_path, alert: "This Jeevika JankaR is not pending for your approval."
      return
    end

    step = current_approval_step(vrp)
    next_sequence = next_approval_sequence(vrp)
    next_status = next_sequence.present? ? 29 + next_sequence : 55

    update_vrp_status!(vrp, next_status)
    log_approval_history(vrp, step, "Approved", params[:remarks])

    message = if next_sequence.present?
      next_step = current_approval_step(vrp)
      "Approved and moved to #{approval_approver_name(next_step)}."
    else
      "Jeevika JankaR final approved."
    end

    redirect_to vrps_path, notice: message
  end

  def reject
    vrp = approvable_vrps.find { |record| record.id == params[:id].to_i }

    unless vrp
      redirect_to approvals_vrps_path, alert: "This Jeevika JankaR is not pending for your approval."
      return
    end

    step = current_approval_step(vrp)
    update_vrp_status!(vrp, 99)
    log_approval_history(vrp, step, "Rejected", params[:remarks])
    redirect_to vrps_path, notice: "Jeevika JankaR rejected."
  end

  def location_options
    level = params[:level].to_s
    labels = location_option_labels(level, params)
    if labels.nil?
      render json: { options: [] }
      return
    end

    render json: { options: labels.map { |label| { value: label, label: label } } }
  end

  private

  def set_form_dependencies
    set_master_options
  end

  def set_edit_dependencies
    @vrp = find_manageable_vrp(params[:id])
    unless @vrp
      redirect_to vrps_path, alert: "Jeevika JankaR record not found."
      return
    end

    ActiveRecord::Associations::Preloader.new(
      records: [@vrp],
      associations: [
        :vrp_profile,
        :vrp_bank_master,
        { bank_passbook_upload_attachment: :blob }
      ]
    ).call
    set_form_dependencies
  end

  def vrp_params
    params.require(:vrp).permit(
      :name,
      :father_husband_name,
      :gender,
      :date_of_birth,
      :date_of_joining,
      :aadhar_no,
      :account_no,
      :bank_name,
      :branch,
      :ifsc_code,
      :vrp_bank_master_id,
      :address,
      :mobile_no,
      :emergency_no,
      :email,
      :fcoc,
      :to_name,
      :cluster_incharge,
      :stakeholder,
      :stakeholder_role,
      :role,
      :user_management_role,
      :person_type,
      :user_name,
      :password,
      :experience_in_years,
      :user_id,
      :is_deleted,
      :is_active,
      :photo,
      :aadhar_upload,
      :bank_passbook_upload,
      project_master_ids: [],
      ics_master_ids: [],
      vrp_type_ids: [],
      village_ids: [],
      gram_panchayat_ids: [],
      vrp_profile_attributes: [
        :id,
        :state_id,
        :district_id,
        :block_id,
        :gram_panchayat_id,
        :village_id,
        :vrp_id,
        :_destroy
      ]
    )
  end

  def vrp_update_params
    permitted = vrp_params
    preserve_existing_vrp_list!(permitted, :gram_panchayat_ids)
    preserve_existing_vrp_list!(permitted, :village_ids)
    permitted
  end

  def preserve_existing_vrp_list!(permitted, key)
    return unless permitted.key?(key)
    return if Array(permitted[key]).reject(&:blank?).any?

    existing_values = Array(@vrp.public_send(key)).reject(&:blank?)
    permitted[key] = existing_values if existing_values.any?
  end

  def vrp_password_confirmed?(vrp)
    confirmed_password = params.dig(:vrp, :confirmed_password).to_s
    return true if vrp.password.to_s.blank? && confirmed_password.blank?

    vrp.password.to_s == confirmed_password
  end

  def controller_current_user
    current_user if respond_to?(:current_user, true)
  end

  def current_app_user_id
    current_app_user&.dig("id") || controller_current_user&.id
  end

  def current_app_user_ids
    ([current_app_user_id] + legacy_current_app_user_ids).compact.uniq
  end

  def legacy_current_app_user_ids
    return [] unless model_ready?(:ModuleEntry)

    username = current_app_user&.dig("username").to_s
    emails = current_app_user_emails
    return [] if username.blank? && emails.blank?

    ModuleEntry.where(module_slug: "new-user").select do |record|
      record.data["user_name"].to_s == username ||
        emails.include?(record.data["email"].to_s.strip.downcase)
    end.map(&:id)
  end

  def admin_user?
    current_app_user&.dig("user_type").to_s.casecmp("admin").zero?
  end

  def own_vrps
    return Vrp.all if current_app_user.blank? || admin_user?

    ids = current_app_user_ids
    emails = current_app_user_emails
    return Vrp.none if ids.blank? && emails.blank?

    scope = Vrp.none
    if ids.any?
      scope = scope.or(Vrp.where(created_by_id: ids))
      scope = scope.or(Vrp.where(user_id: ids)) if Vrp.column_names.include?("user_id")
    end

    if emails.any?
      unassigned_scope = Vrp.where(created_by_id: nil).where("LOWER(email) IN (?)", emails)
      unassigned_scope = unassigned_scope.where(user_id: nil) if Vrp.column_names.include?("user_id")
      scope = scope.or(unassigned_scope)
    end

    scope
  end

  def current_app_user_emails
    emails = [current_app_user&.dig("email")]

    if model_ready?(:User)
      user = User.find_by(user_name: current_app_user&.dig("username")) || User.find_by(id: current_app_user_id)
      emails << user&.email
    end

    emails.compact_blank.map { |email| email.to_s.strip.downcase }.uniq
  end

  def registered_by_name(vrp)
    creator = registered_by_user(vrp)
    return creator.full_name.presence || creator.user_name if creator.respond_to?(:full_name)

    if creator
      full_name = [creator.data["first_name"], creator.data["last_name"]].compact_blank.join(" ")
      return full_name.presence || creator.data["user_name"].presence
    end

    "Unknown"
  end

  def registered_by_user(vrp)
    @registered_by_user_cache ||= {}
    cache_key = vrp.id
    return @registered_by_user_cache[cache_key] if @registered_by_user_cache.key?(cache_key)

    if vrp.created_by_id.present? && vrp.respond_to?(:created_by_type) && vrp.created_by_type.present?
      creator = case vrp.created_by_type
      when "User" then @preloaded_creator_users_by_id&.[](vrp.created_by_id)
      when "ModuleRecord" then @preloaded_creator_records_by_id&.[](vrp.created_by_id)
      end
      return @registered_by_user_cache[cache_key] = creator if creator
    end

    if vrp.created_by_id.present?
      user = @preloaded_creator_users_by_id&.[](vrp.created_by_id)
      record = @preloaded_creator_records_by_id&.[](vrp.created_by_id)
      creator = legacy_registered_by_candidate(vrp, user, record)
      return @registered_by_user_cache[cache_key] = creator if creator
    end

    email_key = vrp.email.to_s.strip.downcase
    user = @preloaded_creator_users_by_email&.[](email_key)
    return @registered_by_user_cache[cache_key] = user if user

    @registered_by_user_cache[cache_key] = @preloaded_creator_records_by_email&.[](email_key)
  end

  def preload_registered_by_users!(vrps)
    creator_ids = vrps.filter_map(&:created_by_id).uniq
    emails = vrps.filter_map { |vrp| vrp.email.to_s.strip.downcase.presence }.uniq

    users = model_ready?(:User) ? User.where(id: creator_ids).or(User.where("LOWER(email) IN (?)", emails)).to_a : []
    records = if model_ready?(:ModuleEntry)
      ModuleEntry
        .where(module_slug: "new-user")
        .where("id IN (:ids) OR LOWER(COALESCE(data::jsonb->>'email', '')) IN (:emails)", ids: creator_ids.presence || [0], emails: emails.presence || [""])
        .order(created_at: :desc)
        .to_a
    else
      []
    end

    @preloaded_creator_users_by_id = users.index_by(&:id)
    @preloaded_creator_records_by_id = records.index_by(&:id)
    @preloaded_creator_users_by_email = users.index_by { |user| user.email.to_s.strip.downcase }
    @preloaded_creator_records_by_email = records.reverse_each.to_a.index_by { |record| record.data["email"].to_s.strip.downcase }
  end

  def legacy_registered_by_candidate(vrp, user, record)
    return record unless user
    return user unless record

    fields = %w[stakeholder stakeholder_role role user_management_role person_type]
    user_score = fields.count do |field|
      vrp.public_send(field).present? && user.respond_to?(field) &&
        vrp.public_send(field).to_s.casecmp(user.public_send(field).to_s).zero?
    end
    record_score = fields.count do |field|
      vrp.public_send(field).present? &&
        vrp.public_send(field).to_s.casecmp(record.data[field].to_s).zero?
    end

    record_score > user_score ? record : user
  end

  def visible_vrps
    return Vrp.all if current_app_user.blank? || admin_user?

    mapped_vrps = cluster_mapped_vrps.to_a
    own_records = own_vrps.to_a
    cluster_scoped = cluster_incharge_login? || mapped_vrps.any?
    base_vrps = cluster_scoped ? own_records + mapped_vrps : own_records

    # Someone who has Jeevika Jankars mapped under them is scoped to those,
    # whatever their role is called. Adding the whole office back on top showed
    # them every Jeevika Jankar of the FCO instead of just their own.
    office_vrps = cluster_scoped ? [] : office_scoped_vrps

    (base_vrps + office_vrps + approval_related_vrps).uniq
  end

  # A staff login that belongs to an FCO office sees every Jeevika Jankar of
  # that office, whoever registered them. A Jeevika Jankar login stays limited
  # to its own records, so this never widens a JJ's own view.
  #
  # Cluster-scoped logins are excluded by the caller, which already knows
  # whether any Jeevika Jankar is mapped under this user.
  def office_scoped_vrps
    return [] if current_app_user&.dig("record_type").to_s == "Vrp"

    offices = AgreementVrpScope.user_office_keys(current_app_user)
    return [] if offices.blank?

    matching_fcoc_values = Vrp.where.not(fcoc: [nil, ""])
      .distinct
      .pluck(:fcoc)
      .select do |fcoc|
        key = AgreementVrpScope.office_key(fcoc)
        key.present? && offices.include?(key)
      end
    matching_fcoc_values.any? ? Vrp.where(fcoc: matching_fcoc_values).order(:id).to_a : []
  end

  def find_visible_vrp(id)
    visible_vrps.to_a.find { |vrp| vrp.id == id.to_i }
  end

  def find_manageable_vrp(id)
    # Admins can manage every VRP. Fetch the requested row directly instead of
    # materializing the entire table just to find one record on edit/show paths.
    return Vrp.find_by(id: id.to_i) if current_app_user.blank? || admin_user?

    # Preserve own-or-mapped authorization without loading every authorized
    # JJ (and their signature images) just to edit/delete one requested row.
    own_vrps.find_by(id: id.to_i) || cluster_mapped_vrps(record_id: id.to_i).first
  end

  def manageable_vrps
    return Vrp.all.to_a if current_app_user.blank? || admin_user?

    (own_vrps.to_a + cluster_mapped_vrps.to_a).uniq
  end

  def cluster_mapped_vrps(record_id: nil)
    labels = current_cluster_incharge_labels
    return Vrp.none if labels.blank?

    scope = Vrp.where.not(cluster_incharge: [nil, ""])
    # A single-row action only needs that row's cluster label. Keep the same
    # fuzzy matcher while avoiding a DISTINCT scan across every JJ's label.
    scope = scope.where(id: record_id) unless record_id.nil?
    matching_labels = scope
      .distinct
      .pluck(:cluster_incharge)
      .select { |cluster_label| labels.any? { |label| cluster_label_matches?(label, cluster_label) } }
    return [] if matching_labels.empty?

    scope.where(cluster_incharge: matching_labels).order(:id).to_a
  end

  def current_cluster_incharge_labels
    labels = [
      current_app_user&.dig("name"),
      current_app_user&.dig("username"),
      current_app_user&.dig("user_name")
    ]

    labels.concat(user_model_cluster_labels)
    labels.concat(legacy_user_cluster_labels)
    labels.compact_blank.uniq
  end

  def cluster_incharge_login?
    current_role = [
      current_app_user&.dig("role"),
      current_app_user&.dig("role_name")
    ].compact_blank.join(" ")
    return true if current_role.downcase.include?("cluster")

    hierarchy_cluster_incharge_labels.any? do |mapped_label|
      current_cluster_incharge_labels.any? { |current_label| cluster_label_matches?(mapped_label, current_label) }
    end
  end

  def user_model_cluster_labels
    return [] unless model_ready?(:User)

    user = User.find_by(user_name: current_app_user&.dig("username")) || User.find_by(id: current_app_user_id)
    return [] unless user

    [user.full_name, user.user_name]
  end

  def legacy_user_cluster_labels
    return [] unless model_ready?(:ModuleEntry)

    username = current_app_user&.dig("username").to_s
    return [] if username.blank?

    # The old ordered Ruby detect decoded every legacy user row.  The predicate
    # is an exact JSON username comparison, so PostgreSQL can return the same
    # newest matching record without materializing unrelated profiles/uploads.
    record = ModuleEntry
      .where(module_slug: "new-user")
      .where("data::jsonb ->> 'user_name' = ?", username)
      .order(created_at: :desc)
      .first
    return [] unless record

    full_name = [record.data["first_name"], record.data["last_name"]].compact_blank.join(" ").presence
    [full_name, record.data["user_name"], record.data["name"]]
  end

  def approval_queue
    scope = approval_candidate_vrps.select { |vrp| approval_visible_after_sent?(vrp) }
    return scope if admin_user?

    scope.select { |vrp| current_user_in_approval_channel?(vrp) }
  end

  def approvable_vrps
    Vrp.all.select { |vrp| approval_pending_for_action?(vrp) && current_user_can_approve?(vrp) }
  end

  def approval_related_vrps
    # A JJ can pass approval_visible_after_sent? only when it either has an
    # approval-history row or has status >= 25. approval_candidate_vrps is
    # exactly that set, so this retains visibility while avoiding an all-JJ
    # scan for every non-admin list request.
    # approval_candidate_vrps is column-narrowed for the approval screen, so the
    # matches are re-loaded in full here. Handing those partial records to the
    # Jeevika Jankar list raised MissingAttributeError on vrp_bank_master_id.
    ids = approval_candidate_vrps.select do |vrp|
      approval_visible_after_sent?(vrp) && current_user_in_approval_channel?(vrp)
    end.map(&:id)

    ids.any? ? Vrp.where(id: ids).to_a : []
  end

  def approval_visible_after_sent?(vrp)
    approval_sent?(vrp) || vrp.status.to_i >= 25 || [55, 99].include?(vrp.status.to_i)
  end

  def approval_pending_for_action?(vrp)
    !(
      [55, 99].include?(vrp.status.to_i) ||
        approval_complete?(vrp) ||
        approval_rejected?(vrp) ||
        vrp.status.to_i < 25 ||
        (vrp.status.to_i == 25 && !approval_sent?(vrp))
    )
  end

  def current_user_can_approve?(vrp)
    step = current_approval_step(vrp)
    return false unless step
    return false if approval_step_closed?(vrp, step)

    approver_matches_current_user?(step.data["approver_approved_by"].to_s) ||
      approver_matches_current_user?(approval_approver_name(step))
  end

  def current_user_in_approval_channel?(vrp)
    approval_steps_for(vrp).any? { |step| approval_step_matches_current_user?(step) } ||
      approval_history_for(vrp).any? { |record| approval_history_matches_current_user?(record) }
  end

  def approval_step_matches_current_user?(step)
    approver_matches_current_user?(step.data["approver_approved_by"].to_s) ||
      approver_matches_current_user?(approval_approver_name(step))
  end

  def approval_history_matches_current_user?(record)
    approver_matches_current_user?(record.data["approver"].to_s) ||
      approver_matches_current_user?(record.data["action_by"].to_s)
  end

  def approval_display_step(vrp)
    current_approval_step(vrp) ||
      approval_steps_for(vrp).reverse.find { |step| approval_step_closed?(vrp, step) } ||
      approval_steps_for(vrp).last
  end

  def current_approval_step(vrp)
    sequence = current_approval_sequence(vrp)
    approval_steps_for(vrp).find { |record| approval_sequence(record) == sequence }
  end

  def current_approval_sequence(vrp)
    return nil if [55, 99].include?(vrp.status.to_i) || approval_rejected?(vrp)
    return nil unless approval_sent?(vrp)

    approval_steps_for(vrp)
      .find { |step| !approval_step_closed?(vrp, step) }
      &.then { |step| approval_sequence(step) }
  end

  def next_approval_sequence(vrp)
    sequence = current_approval_sequence(vrp).to_i
    approved_sequences = approved_approval_sequences(vrp)

    approval_steps_for(vrp)
      .select { |record| approval_sequence(record) > sequence }
      .find { |step| !approved_sequences.include?(approval_sequence(step)) && !approval_step_closed?(vrp, step) }
      &.then { |step| approval_sequence(step) }
  end

  def approval_steps_for(vrp)
    return [] unless model_ready?(:ModuleEntry)

    @approval_steps_for_cache ||= {}
    cache_key = vrp.id
    return @approval_steps_for_cache[cache_key] if @approval_steps_for_cache.key?(cache_key)

    creator_identities = vrp_creator_identities(vrp)
    return @approval_steps_for_cache[cache_key] = [] if creator_identities.blank?

    matching_records = approval_master_records.select do |record|
        record_stakeholder = record.data["stakeholder_name"].to_s
        record_vrp_name = record.data["vrp_name"].to_s

        active_module_record?(record) &&
          approval_registration_module?(record.data["module_name"]) &&
          vrp_name_matches?(record_vrp_name, vrp) &&
          creator_identities.any? do |identity|
            module_value_matches?(record_stakeholder, identity[:stakeholder]) &&
              approval_identity_filters_match?(record, identity)
          end
      end

    selected_channel = matching_records
      .group_by { |record| approval_channel_key(record) }
      .values
      .max_by { |records| approval_channel_priority(records) } || []

    steps = selected_channel
      .group_by { |record| approval_sequence(record) }
      .values
      .map { |records| records.max_by { |record| approval_record_priority(record) } }
      .sort_by { |record| approval_sequence(record) }

    @approval_steps_for_cache[cache_key] = steps
  end

  def approval_sequence(record)
    approval_sequence_from_level(record.data["approval_level"])
  end

  def approval_sequence_from_level(level)
    normalized = level.to_s.downcase.gsub(/\s+/, " ").strip
    approval_ordinals.each do |label, sequence|
      return sequence if normalized.include?(label)
    end

    normalized[/\b(?:approval|level|lvl|l)\s*[-#:]?\s*(\d+)\b/, 1].to_i.presence ||
      normalized[/\A\s*(\d+)(?:st|nd|rd|th)?\s*(?:approval)?\s*\z/, 1].to_i.presence ||
      normalized[/\b(\d+)(?:st|nd|rd|th)?\s+approval\b/, 1].to_i.presence ||
      1
  end

  def approval_ordinals
    {
      "first" => 1,
      "1st" => 1,
      "frist" => 1,
      "second" => 2,
      "2nd" => 2,
      "secound" => 2,
      "seconed" => 2,
      "third" => 3,
      "3rd" => 3,
      "thrid" => 3,
      "fourth" => 4,
      "4th" => 4,
      "forth" => 4,
      "fifth" => 5,
      "5th" => 5,
      "sixth" => 6,
      "6th" => 6,
      "seventh" => 7,
      "7th" => 7,
      "eighth" => 8,
      "8th" => 8,
      "ninth" => 9,
      "9th" => 9,
      "tenth" => 10,
      "10th" => 10
    }
  end

  def approver_labels
    return @approver_labels if defined?(@approver_labels)

    name = current_app_user&.dig("name").to_s
    username = current_app_user&.dig("username").to_s
    role = current_app_user&.dig("role").to_s
    office = current_app_user&.dig("office").to_s

    labels = [
      name,
      username,
      role.present? && name.present? ? "#{name} (#{role})" : nil,
      role.present? && username.present? ? "#{username} (#{role})" : nil,
      office.present? && name.present? ? "#{name} (#{office})" : nil
    ]
    labels.concat(user_model_approver_labels)
    labels.concat(legacy_user_approver_labels)

    @approver_labels = labels.compact_blank.uniq
  end

  def user_model_approver_labels
    return [] unless model_ready?(:User)

    user = User.find_by(user_name: current_app_user&.dig("username")) || User.find_by(id: current_app_user_id)
    return [] unless user

    full_name = user.full_name.presence
    [
      full_name,
      user.user_name,
      user.role.present? && full_name.present? ? "#{full_name} (#{user.role})" : nil,
      user.role.present? && user.user_name.present? ? "#{user.user_name} (#{user.role})" : nil,
      user.office.present? && full_name.present? ? "#{full_name} (#{user.office})" : nil
    ]
  end

  def legacy_user_approver_labels
    return [] unless model_ready?(:ModuleEntry)

    username = current_app_user&.dig("username").to_s
    return [] if username.blank?

    record = ModuleEntry
      .where(module_slug: "new-user")
      .order(created_at: :desc)
      .detect { |row| row.data["user_name"].to_s == username }
    return [] unless record

    full_name = [record.data["first_name"], record.data["last_name"]].compact_blank.join(" ").presence
    role = record.data["role"].presence
    office = record.data["office"].presence
    [
      full_name,
      record.data["user_name"].presence,
      role.present? && full_name.present? ? "#{full_name} (#{role})" : nil,
      role.present? && record.data["user_name"].present? ? "#{record.data["user_name"]} (#{role})" : nil,
      office.present? && full_name.present? ? "#{full_name} (#{office})" : nil
    ]
  end

  def approver_matches_current_user?(approver)
    return false if approver.to_s.strip.blank?

    normalized_approver = normalize_approver_label(approver)

    approver_labels.any? do |label|
      normalized_label = normalize_approver_label(label)
      approver.to_s == label.to_s ||
        normalized_approver == normalized_label ||
        normalized_approver.include?(normalized_label) ||
        normalized_label.include?(normalized_approver)
    end
  end

  def normalize_approver_label(label)
    label.to_s.sub(/\s*\([^)]*\)\s*\z/, "").strip.downcase
  end

  def cluster_label_matches?(expected, actual)
    cached_person_label_match(expected, actual) { uncached_cluster_label_matches?(expected, actual) }
  end

  def uncached_cluster_label_matches?(expected, actual)
    expected_values = cluster_label_match_values(expected)
    actual_values = cluster_label_match_values(actual)
    return false if expected_values.blank? || actual_values.blank?
    return true if (expected_values & actual_values).any?

    expected_values.any? do |expected_value|
      actual_values.any? { |actual_value| similar_person_label?(expected_value, actual_value) }
    end
  end

  def cluster_label_match_values(label)
    base = label.to_s.sub(/\s*\([^)]*\)\s*\z/, "")
    [label, base].map { |value| normalize_person_label(value) }.reject { |value| value.blank? || value.length < 3 }.uniq
  end

  def normalize_person_label(value)
    cached_normalized_person_label(value) { value.to_s.downcase.gsub(/[^a-z0-9]+/, " ").squish }
  end

  def similar_person_label?(left, right)
    left_words = left.split
    right_words = right.split
    return false unless left_words.size == right_words.size
    return false if left_words.size < 2
    return false unless left_words.last == right_words.last

    left_words.zip(right_words).all? { |left_word, right_word| left_word == right_word || one_edit_apart?(left_word, right_word) }
  end

  def one_edit_apart?(left, right)
    return false if left.blank? || right.blank?
    return false if (left.length - right.length).abs > 1

    longer, shorter = [left, right].sort_by(&:length).reverse
    edits = 0
    longer_index = 0
    shorter_index = 0

    while longer_index < longer.length && shorter_index < shorter.length
      if longer[longer_index] == shorter[shorter_index]
        longer_index += 1
        shorter_index += 1
      else
        edits += 1
        return false if edits > 1

        longer_index += 1
        shorter_index += 1 if longer.length == shorter.length
      end
    end

    edits + (longer.length - longer_index) <= 1
  end

  def module_value_matches?(expected, actual)
    return true if expected.blank?

    normalize_approver_label(expected).casecmp(normalize_approver_label(actual)).zero?
  end

  def approval_registration_module?(module_name)
    module_name.blank? || APPROVAL_REGISTRATION_MODULES.any? { |name| module_value_matches?(module_name, name) }
  end

  def approval_office_matches?(expected, actual)
    expected.blank? || actual.blank? || module_value_matches?(expected, actual)
  end

  def approval_identity_filters_match?(record, identity)
    approval_office_matches?(approval_record_office(record), identity[:office]) &&
      approval_office_matches?(record.data["office_category"], identity[:office_category]) &&
      approval_user_name_matches?(record.data["user_name"], identity_user_name_values(identity))
  end

  def approval_record_office(record)
    record.data["sub_office_name"].presence || record.data["office"]
  end

  def approval_user_name_matches?(expected, actual)
    return true if expected.blank?

    Array(actual).compact_blank.any? { |value| module_value_matches?(expected, value) }
  end

  def identity_user_name_values(identity)
    (Array(identity[:user_names]) + [identity[:user_name]]).compact_blank.uniq
  end

  def vrp_name_matches?(expected, vrp)
    return true if expected.blank?

    [vrp_approval_label(vrp), vrp.name].compact.any? { |label| module_value_matches?(expected, label) }
  end

  def vrp_approval_label(vrp)
    [vrp.name.presence, vrp.mobile_no.presence].compact.join(" - ").presence
  end

  def approval_record_priority(record)
    [(record.data["user_name"].present? || record.data["vrp_name"].present?) ? 1 : 0, record.id]
  end

  def approval_channel_key(record)
    data = record.data
    [
      data["module_name"],
      data["stakeholder_name"],
      data["user_name"],
      data["status"],
      data["role"].presence || data["role_name"],
      data["stakeholder_role"],
      data["user_management_role"],
      data["person_type"],
      approval_record_office(record),
      data["office_category"],
      data["vrp_name"]
    ].map { |value| normalize_approver_label(value) }
  end

  def approval_channel_priority(records)
    [
      records.sum { |record| approval_channel_specificity(record) },
      records.map(&:id).compact.max.to_i
    ]
  end

  def approval_channel_specificity(record)
    data = record.data
    [
      data["user_name"],
      data["vrp_name"],
      data["role"].presence || data["role_name"],
      data["stakeholder_role"],
      data["user_management_role"],
      data["person_type"],
      approval_record_office(record),
      data["office_category"]
    ].count(&:present?)
  end

  def vrp_status_label(vrp)
    return "Rejected" if vrp.status.to_i == 99 || approval_rejected?(vrp)
    return "Final Approved" if vrp.status.to_i == 55 || approval_complete?(vrp)

    if approval_sent?(vrp)
      "Pending at #{approval_approver_name(current_approval_step(vrp))}"
    else
      "Submitted"
    end
  end

  def vrp_status_class(vrp)
    label = vrp_status_label(vrp).to_s
    return "rejected" if label.include?("Rejected")
    return "approved" if label.include?("Approved")
    return "pending" if label.include?("Pending")

    "submitted"
  end

  def approval_approver_name(step)
    step&.data&.[]("approver_approved_by").presence || "Approver"
  end

  def vrp_creator_role(vrp)
    return current_app_user&.dig("role") if vrp.created_by_id.blank?

    if model_ready?(:User)
      role = User.find_by(id: vrp.created_by_id)&.role
      return role if role.present?
    end

    return current_app_user&.dig("role") unless model_ready?(:ModuleEntry)

    ModuleEntry.find_by(id: vrp.created_by_id)&.data&.[]("role").presence ||
      current_app_user&.dig("role")
  end

  def vrp_creator_stakeholder(vrp)
    return current_app_user&.dig("stakeholder") if vrp.created_by_id.blank?

    if model_ready?(:User)
      stakeholder = User.find_by(id: vrp.created_by_id)&.stakeholder
      return stakeholder if stakeholder.present?
    end

    return current_app_user&.dig("stakeholder") unless model_ready?(:ModuleEntry)

    ModuleEntry.find_by(id: vrp.created_by_id)&.data&.[]("stakeholder").presence || current_app_user&.dig("stakeholder")
  end

  def vrp_creator_identities(vrp)
    identities = []

    if vrp.created_by_id.present? && model_ready?(:User)
      user = approval_users_by_id[vrp.created_by_id.to_s]
      identities << user_approval_identity(user) if user
    end

    if model_ready?(:User)
      matched_users = []
      matched_users.concat(Array(approval_users_by_email[vrp.email.to_s.downcase])) if vrp.email.present?
      matched_users.concat(Array(approval_users_by_mobile[vrp.mobile_no.to_s])) if vrp.mobile_no.present?
      matched_users.compact.uniq.each do |user|
        identities << user_approval_identity(user)
      end
    end

    if vrp.created_by_id.present? && model_ready?(:ModuleEntry)
      record = approval_new_users_by_id[vrp.created_by_id.to_s]
      identities << record_approval_identity(record) if record
    end

    if model_ready?(:ModuleEntry)
      matched_records = approval_new_user_records.select do |record|
        (vrp.email.present? && record.data["email"].to_s.casecmp(vrp.email.to_s).zero?) ||
          (vrp.mobile_no.present? && record.data["mobile_no"].to_s == vrp.mobile_no.to_s)
      end
      matched_records.each do |record|
        identities << record_approval_identity(record)
      end
    end

    owned = usable_approval_identities(identities)
    return owned if owned.any?

    # Which approval channel a Jeevika Jankar belongs to is a property of that
    # record, not of whoever opens the list. Mixing the viewer's own identity in
    # here made one record read "Pending at" two different names depending on
    # who was looking. It stays only as the fallback it was meant to be: a
    # record whose creator cannot be resolved still needs something to match on.
    return [] if current_app_user.blank?

    usable_approval_identities([current_approval_identity])
  end

  def usable_approval_identities(identities)
    identities
      .select { |identity| identity[:stakeholder].present? && (identity[:role].present? || identity_user_name_values(identity).present?) }
      .uniq
  end

  def current_approval_identity
    user_names = [
      current_app_user&.dig("username"),
      current_app_user&.dig("user_name"),
      current_app_user&.dig("name")
    ]

    {
      role: current_app_user&.dig("role").presence || current_app_user&.dig("role_name"),
      stakeholder: current_app_user&.dig("stakeholder"),
      stakeholder_role: current_app_user&.dig("stakeholder_role"),
      user_management_role: current_app_user&.dig("user_management_role"),
      person_type: current_app_user&.dig("person_type"),
      office: current_app_user&.dig("sub_office_name").presence || current_app_user&.dig("office"),
      office_category: current_app_user&.dig("office_category").presence || current_app_user&.dig("office_name"),
      user_name: user_names.compact_blank.first,
      user_names: user_names
    }
  end

  def user_approval_identity(user)
    user_names = [user.user_name, user.full_name]

    {
      role: user.role.presence || (user.role_name if user.respond_to?(:role_name)),
      stakeholder: user.stakeholder,
      stakeholder_role: user.stakeholder_role,
      user_management_role: user.user_management_role,
      person_type: user.respond_to?(:person_type) ? user.person_type : nil,
      office: user.respond_to?(:sub_office_name) ? user.sub_office_name.presence || user.office : user.office,
      office_category: (user.respond_to?(:office_category) ? user.office_category : nil).presence || (user.respond_to?(:office_name) ? user.office_name : nil),
      user_name: user.user_name,
      user_names: user_names
    }
  end

  def record_approval_identity(record)
    full_name = [record.data["first_name"], record.data["last_name"]].compact_blank.join(" ")

    {
      role: record.data["role"].presence || record.data["role_name"],
      stakeholder: record.data["stakeholder"],
      stakeholder_role: record.data["stakeholder_role"],
      user_management_role: record.data["user_management_role"],
      person_type: record.data["person_type"],
      office: record.data["sub_office_name"].presence || record.data["office"],
      office_category: record.data["office_category"].presence || record.data["office_name"],
      user_name: record.data["user_name"],
      user_names: [record.data["user_name"], full_name, record.data["name"]]
    }
  end

  def apply_current_identity_to_vrp(vrp)
    return unless current_app_user.present?

    {
      stakeholder: current_app_user["stakeholder"],
      stakeholder_role: current_app_user["stakeholder_role"],
      role: current_app_user["role"].presence || current_app_user["role_name"],
      user_management_role: current_app_user["user_management_role"],
      person_type: current_app_user["person_type"]
    }.each do |attribute, value|
      next if value.blank? || !vrp.respond_to?("#{attribute}=")
      next if vrp.public_send(attribute).present?

      vrp.public_send("#{attribute}=", value)
    end
  end

  def approval_history_for(vrp)
    return [] unless model_ready?(:ModuleEntry)

    @approval_history_for_cache ||= {}
    cache_key = vrp.id
    return @approval_history_for_cache[cache_key] if @approval_history_for_cache.key?(cache_key)

    @approval_history_for_cache[cache_key] = approval_history_records_by_vrp_id[vrp.id.to_s] || []
  end

  def preload_approval_lookup_data!
    approval_master_records
    approval_history_records_by_vrp_id
    approval_new_user_records
    approval_candidate_vrps
    approval_users_by_id
  end

  def approval_candidate_vrps
    @approval_candidate_vrps ||= begin
      history_vrp_ids = approval_history_records_by_vrp_id.keys
      scope = Vrp.where("status >= ?", 25)
      scope = scope.or(Vrp.where(id: history_vrp_ids)) if history_vrp_ids.any?
      # The approval table and its identity checks only read these attributes.
      # Avoid materializing bank, address, and attachment fields for every JJ.
      scope.select(:id, :name, :mobile_no, :email, :status, :created_by_id).to_a
    end
  end

  def approval_master_records
    @approval_master_records ||= ModuleEntry
      .where(module_slug: "approval-master")
      .order(created_at: :asc)
      .to_a
  end

  def approval_history_records_by_vrp_id
    @approval_history_records_by_vrp_id ||= ModuleEntry
      .where(module_slug: "vrp-approval-history")
      .order(created_at: :asc)
      .to_a
      .group_by { |record| record.data["vrp_id"].to_s }
  end

  def approval_new_user_records
    @approval_new_user_records ||= begin
      creator_ids = approval_candidate_vrps.filter_map(&:created_by_id).uniq
      emails = approval_candidate_vrps.filter_map { |vrp| vrp.email.to_s.downcase.presence }.uniq
      mobiles = approval_candidate_vrps.filter_map { |vrp| vrp.mobile_no.to_s.presence }.uniq
      scope = ModuleEntry.where(module_slug: "new-user")
      matches = scope.none
      matches = matches.or(scope.where(id: creator_ids)) if creator_ids.any?
      matches = matches.or(scope.where("LOWER(data::jsonb ->> 'email') IN (?)", emails)) if emails.any?
      matches = matches.or(scope.where("data::jsonb ->> 'mobile_no' IN (?)", mobiles)) if mobiles.any?
      matches.to_a
    end
  end

  def approval_new_users_by_id
    @approval_new_users_by_id ||= approval_new_user_records.index_by { |record| record.id.to_s }
  end

  def approval_users_by_id
    return {} unless model_ready?(:User)

    @approval_users_by_id ||= begin
      creator_ids = approval_candidate_vrps.filter_map(&:created_by_id).uniq
      emails = approval_candidate_vrps.filter_map { |vrp| vrp.email.to_s.downcase.presence }.uniq
      mobiles = approval_candidate_vrps.filter_map { |vrp| vrp.mobile_no.to_s.presence }.uniq
      scope = User.none
      scope = scope.or(User.where(id: creator_ids)) if creator_ids.any?
      scope = scope.or(User.where("LOWER(email) IN (?)", emails)) if emails.any?
      scope = scope.or(User.where(mobile_no: mobiles)) if mobiles.any?
      users = scope.to_a
      @approval_users_by_email = users.group_by { |user| user.email.to_s.downcase }
      @approval_users_by_mobile = users.group_by { |user| user.mobile_no.to_s }
      users.index_by { |user| user.id.to_s }
    end
  end

  def approval_users_by_email
    approval_users_by_id
    @approval_users_by_email || {}
  end

  def approval_users_by_mobile
    approval_users_by_id
    @approval_users_by_mobile || {}
  end

  def approval_sent?(vrp)
    approval_history_for(vrp).any? do |record|
      ["Sent for Approval", "Approved", "Rejected"].include?(record.data["action"].to_s)
    end
  end

  def approval_rejected?(vrp)
    approval_history_for(vrp).any? { |record| record.data["action"].to_s == "Rejected" }
  end

  def approval_complete?(vrp)
    steps = approval_steps_for(vrp)
    return false if steps.blank?

    steps.all? { |step| approval_step_closed?(vrp, step) }
  end

  def approved_approval_sequences(vrp)
    approval_history_for(vrp)
      .select { |record| record.data["action"].to_s == "Approved" }
      .map { |record| approval_sequence_from_level(record.data["approval_level"]) }
      .uniq
  end

  def approval_step_closed?(vrp, step)
    closing_approval_history(vrp, step).present?
  end

  def closing_approval_history(vrp, step)
    step_sequence = approval_sequence(step)
    step_approver = normalize_approver_label(approval_approver_name(step))

    approval_history_for(vrp).find do |record|
      ["Approved", "Rejected"].include?(record.data["action"].to_s) &&
        (
          approval_sequence_from_level(record.data["approval_level"]) == step_sequence ||
            normalize_approver_label(record.data["approver"]) == step_approver
        )
    end
  end

  def update_vrp_status!(vrp, status)
    vrp.update_columns(status: status, updated_at: Time.current)
    vrp.status = status
  end

  def log_approval_history(vrp, step, action, remarks)
    return unless model_ready?(:ModuleEntry)

    ModuleEntry.create!(
      module_slug: "vrp-approval-history",
      data: {
        "vrp_id" => vrp.id,
        "approval_level" => step&.data&.[]("approval_level").presence || "Approval",
        "approver" => approval_approver_name(step),
        "action" => action,
        "remarks" => remarks.to_s,
        "status" => vrp_status_label(vrp),
        "action_by" => current_app_user&.dig("name").presence || current_app_user&.dig("username").to_s
      }
    )
  end

  def set_master_options
    sync_existing_vrp_master_records

    @stakeholder_options = text_module_record_options("stakeholder-master", "stakeholder_name_in_english")
    @stakeholder_role_options = text_module_record_options("stakeholder-role", "stakeholder_role")
    @role_options = text_module_record_options("role-name", "role_name")
    @user_management_role_options = text_module_record_options("user-management-role", "user_management_role")
    @person_type_options = text_module_record_options("person-type", "person_type")
    @role_management_mappings = role_management_mappings
    @vrp_type_options = vrp_type_options
    @project_master_options = project_master_options
    @office_management_mappings = office_management_mappings
    @fcoc_options = fcoc_options
    @to_options = to_options
    @current_user_office_name = current_user_office_name
    @cluster_incharge_user_mappings = cluster_incharge_user_mappings
    @cluster_incharge_options = cluster_incharge_options
    editing_vrp = @vrp&.persisted?
    @state_options = location_state_options
    @district_options = editing_vrp ? location_district_options : []
    @block_options = editing_vrp ? location_block_options : []
    # The view builds the hierarchy only on an escaped-attribute cache miss.
    @gram_panchayat_options = editing_vrp ? location_gram_panchayat_options : []
    @village_options = editing_vrp ? location_village_options : []

    if editing_vrp
      context = vrp_saved_location_names(@vrp)
      @selected_state = context[:state]
      @selected_district = context[:district]
      @selected_block = context[:block]
      @selected_gram_panchayats = vrp_saved_gp_names(@vrp)
      @selected_villages = vrp_saved_village_names(@vrp)

      if @vrp.cluster_incharge.present? && !@cluster_incharge_options.any? { |opt| Array(opt).first == @vrp.cluster_incharge || Array(opt).last == @vrp.cluster_incharge }
        @cluster_incharge_options.unshift([@vrp.cluster_incharge, @vrp.cluster_incharge])
      end
      if @vrp.to_name.present? && !@to_options.any? { |opt| Array(opt).first == @vrp.to_name || Array(opt).last == @vrp.to_name }
        @to_options.unshift([@vrp.to_name, @vrp.to_name])
      end
      if @vrp.fcoc.present? && !@fcoc_options.any? { |opt| Array(opt).first == @vrp.fcoc || Array(opt).last == @vrp.fcoc }
        @fcoc_options.unshift([@vrp.fcoc, @vrp.fcoc])
      end
    end
  end

  def vrp_type_options
    module_options = module_record_options("add-vrp-type", ["jeevika_jankar_type_name", "vrp_type_name"])
    return module_options if module_options.any?

    if model_ready?(:VrpType)
      options = VrpType.where(is_active: true, is_deleted: false).order(:type_name).pluck(:type_name, :id)
      return options if options.any?
    end

    module_record_options("position-type", "position_type_name")
  end

  def project_master_options
    module_record_options("project-master", "project_name")
  end

  def office_management_mappings
    office_mapping_master_mappings
  end

  def current_user_office_category
    return "" if admin_user?

    current_user_model&.then { |user| user.respond_to?(:office_category) ? user.office_category : nil }.presence ||
      current_user_model&.then { |user| user.respond_to?(:office_name) ? user.office_name : nil }.presence ||
      current_user_model&.then { |user| user.respond_to?(:parent_office) ? user.parent_office : nil }.presence ||
      current_app_user&.dig("office_category").presence ||
      current_app_user&.dig("office_name").presence
  end

  def current_user_office_name
    return "" if admin_user?

    user = current_user_model
    (user.respond_to?(:sub_office_name) ? user.sub_office_name : nil).presence ||
      user&.office.presence ||
      current_app_user&.dig("sub_office_name").presence ||
      current_app_user&.dig("office_name").presence ||
      current_app_user&.dig("office").presence
  end

  def current_user_model
    return @current_user_model if defined?(@current_user_model)
    return @current_user_model = nil unless model_ready?(:User)

    username = current_app_user&.dig("username").to_s
    email = current_app_user&.dig("email").to_s
    @current_user_model =
      User.find_by(id: current_app_user_id) ||
      (username.present? ? User.find_by(user_name: username) : nil) ||
      (email.present? ? User.find_by(email: email) : nil)
  end

  def fcoc_options
    current_category = current_user_office_category
    return [[current_category, current_category]] if current_category.present?

    (
      @office_management_mappings.filter_map { |mapping| mapping[:office_category].presence } +
      text_module_record_options("office-category-add", ["office_name", "category_name"])
    ).compact_blank.uniq.map { |office_category| [office_category, office_category] }
  end

  def to_options
    current_category = current_user_office_category
    selected_category = current_category.presence
    offices = @office_management_mappings
      .select { |mapping| selected_category.blank? || mapping[:office_category].to_s.casecmp(selected_category).zero? }
      .filter_map { |mapping| mapping[:office_name].presence }

    offices.compact_blank.uniq.map { |office_name| [office_name, office_name] }
  end

  def mapped_office_name?(office_name)
    normalized_office_name = office_name.to_s.strip.downcase
    return false if normalized_office_name.blank?

    @office_management_mappings.any? do |mapping|
      mapping[:office_name].to_s.strip.downcase == normalized_office_name
    end
  end

  def registered_user_office_mappings
    user_model_office_mappings + module_record_user_office_mappings
  end

  def user_model_office_mappings
    return [] unless model_ready?(:User)

    User.order(created_at: :desc).filter_map do |user|
      next unless user.status.blank? || user.status.to_s.casecmp("Active").zero?

      office_category = user_office_category(user)
      office_name = user_office_name(user)
      next if office_category.blank? && office_name.blank?

      {
        stakeholder: user.respond_to?(:stakeholder) ? user.stakeholder.to_s.strip : "",
        parent_office: user.respond_to?(:parent_office) ? user.parent_office.to_s.strip : "",
        office_category: office_category,
        office_name: office_name,
        office: office_name,
        office_level: ""
      }
    end.uniq
  end

  def module_record_user_office_mappings
    return [] unless model_ready?(:ModuleEntry)

    ModuleEntry
      .where(module_slug: "new-user")
      .order(created_at: :desc)
      .select { |record| active_module_record?(record) }
      .filter_map do |record|
        office_category = record.data["office_category"].presence || record.data["office_name"].presence || record.data["parent_office"].to_s.strip
        office_name = record.data["sub_office_name"].presence || record.data["office"].to_s.strip
        next if office_category.blank? && office_name.blank?

        {
          stakeholder: record.data["stakeholder"].to_s.strip,
          parent_office: record.data["parent_office"].to_s.strip,
          office_category: office_category,
          office_name: office_name,
          office: office_name,
          office_level: ""
        }
      end.uniq
  end

  def office_category_master_mappings
    return [] unless model_ready?(:ModuleEntry)

    (ModuleMirror.rows_for(["office-category-add", "office-mapping-add"]) ||
      ModuleEntry
        .where(module_slug: ["office-category-add", "office-mapping-add"])
        .order(created_at: :desc))
      .select { |record| active_module_record?(record) }
      .map do |record|
        office_category = first_present_data(record, "office_category", "category_name", "office_name", "office").to_s.strip
        office_name = record.module_slug == "office-mapping-add" ? first_present_data(record, "sub_office_name", "office_mapping", "office").to_s.strip : ""
        {
          stakeholder: first_present_data(record, "stakeholder_category", "stakeholder_name", "stakeholder").to_s.strip,
          parent_office: first_present_data(record, "parent_office", "parent_office_name", "parent_category").to_s.strip,
          office_category: office_category,
          office_name: office_name,
          office: office_name,
          office_level: first_present_data(record, "office_level").to_s.strip
        }
      end
      .reject { |mapping| mapping[:office_category].blank? }
      .uniq
  end

  def office_mapping_master_mappings
    office_category_master_mappings.select { |mapping| mapping[:office_name].present? }
  end

  def user_office_category(user)
    (user.respond_to?(:office_category) ? user.office_category : nil).presence ||
      (user.respond_to?(:office_name) ? user.office_name : nil).presence ||
      (user.respond_to?(:parent_office) ? user.parent_office : nil).to_s.strip
  end

  def user_office_name(user)
    (user.respond_to?(:sub_office_name) ? user.sub_office_name : nil).presence ||
      (user.respond_to?(:office) ? user.office : nil).to_s.strip
  end

  def cluster_incharge_options
    cluster_incharge_user_mappings.map { |mapping| [mapping[:label], mapping[:value]] }
  end

  def cluster_incharge_user_mappings
    return @cluster_incharge_user_mappings if defined?(@cluster_incharge_user_mappings)

    @cluster_incharge_user_mappings = hierarchy_cluster_incharge_labels
      .filter_map { |label| cluster_mapping_from_hierarchy_label(label) }
      .map { |mapping| enrich_cluster_mapping_from_user(mapping) }
      .uniq { |mapping| normalize_approver_label(mapping[:value]) }
  end

  def cluster_mapping_from_hierarchy_label(label)
    label = label.to_s.strip
    return if label.blank?

    name = label.sub(/\s*\([^)]*\)\s*\z/, "").strip
    return if name.blank?

    {
      label: label,
      value: name,
      office_category: "",
      office_name: "",
      parent_office: ""
    }
  end

  def enrich_cluster_mapping_from_user(mapping)
    return mapping unless model_ready?(:User)

    @cluster_mapping_users ||= User.order(:first_name, :last_name, :user_name).to_a
    matching_users = @cluster_mapping_users.select do |candidate|
      candidate_status = candidate.respond_to?(:status) ? candidate.status : nil
      next false unless candidate_status.blank? || candidate_status.to_s.casecmp("Active").zero?

      candidate_name = (candidate.respond_to?(:full_name) ? candidate.full_name : nil).presence ||
        (candidate.respond_to?(:user_name) ? candidate.user_name : nil)
      normalize_approver_label(candidate_name) == normalize_approver_label(mapping[:value]) ||
        normalize_approver_label(candidate.respond_to?(:user_name) ? candidate.user_name : nil) == normalize_approver_label(mapping[:value])
    end
    # A person can have separate FCO and CC registrations with the same base
    # name. Resolve a hierarchy CC to their CC registration before enriching
    # the FCO/TO fields used by the registration picker.
    user = matching_users.find do |candidate|
      role = (candidate.respond_to?(:role_name) ? candidate.role_name : nil).presence ||
        (candidate.respond_to?(:role) ? candidate.role : nil)
      role.to_s.downcase.include?("cluster")
    end || matching_users.first
    return mapping unless user

    role = (user.respond_to?(:role_name) ? user.role_name : nil).presence ||
      (user.respond_to?(:role) ? user.role : nil)
    name = (user.respond_to?(:full_name) ? user.full_name : nil).presence ||
      (user.respond_to?(:user_name) ? user.user_name : nil) ||
      mapping[:value]
    mapping.merge(
      label: role.present? ? "#{name}(#{role})" : mapping[:label],
      value: name,
      office_category: (user.respond_to?(:office_name) ? user.office_name : nil).presence || user_office_category(user),
      office_name: user_office_name(user),
      parent_office: user.respond_to?(:parent_office) ? user.parent_office.to_s.strip : ""
    )
  end

  def hierarchy_cluster_incharge_labels
    return [] unless model_ready?(:ModuleEntry)

    labels = (ModuleMirror.relation_for("user-hierarchy-mapping") || ModuleEntry.where(module_slug: "user-hierarchy-mapping"))
      .order(updated_at: :desc)
      .select { |record| active_module_record?(record) }
      .select do |record|
        admin_user? ||
          hierarchy_level_1_matches_current_user?(record.data["level_1_user"]) ||
          hierarchy_cluster_incharges_match_current_office?(record)
      end
      .flat_map { |record| hierarchy_cluster_incharge_labels_for_record(record) }
      .compact_blank
      .uniq

    (labels + dashboard_visible_hierarchy_cluster_labels).compact_blank.uniq
  end

  def dashboard_visible_hierarchy_cluster_labels
    return [] unless model_ready?(:ModuleEntry)

    current_labels = current_hierarchy_user_labels
    return [] if current_labels.blank?

    (ModuleMirror.relation_for("user-hierarchy-mapping") || ModuleEntry.where(module_slug: "user-hierarchy-mapping"))
      .order(updated_at: :desc)
      .select { |record| active_module_record?(record) }
      .flat_map do |record|
        next [] unless hierarchy_level_1_matches_current_user?(record.data["level_1_user"])

        hierarchy_level_2_labels_for_record(record).select { |label| cluster_incharge_user_label?(label) || user_record_cluster_incharge_label?(label) }
      end
      .compact_blank
      .uniq
  end

  def hierarchy_level_1_matches_current_user?(level_1_user)
    stored_labels = hierarchy_label_match_values(level_1_user)
    return false if stored_labels.blank?

    current_hierarchy_user_labels.any? do |label|
      (stored_labels & hierarchy_label_match_values(label)).any?
    end
  end

  # Some FCOC accounts are saved with an office-based login (for example
  # FCO-Bhawanipatna), while the hierarchy's level-1 value contains a person's
  # name. In that case identity matching cannot find the hierarchy even though
  # its Cluster Incharges are posted to the same FCOC. Use the CC posting as a
  # scoped fallback so an FCOC sees its own CCs, never CCs from another office.
  def hierarchy_cluster_incharges_match_current_office?(record)
    current_office_key = AgreementVrpScope.office_key(current_user_office_category)
    return false if current_office_key.blank?

    hierarchy_cluster_incharge_labels_for_record(record).any? do |label|
      mapping = cluster_mapping_from_hierarchy_label(label)
      next false unless mapping

      enriched = enrich_cluster_mapping_from_user(mapping)
      mapped_office = enriched[:office_category].presence || enriched[:parent_office]
      AgreementVrpScope.office_key(mapped_office) == current_office_key
    end
  end

  def current_hierarchy_user_labels
    role = current_app_user&.dig("role").presence || current_app_user&.dig("role_name")
    name = current_app_user&.dig("name").to_s.strip
    username = current_app_user&.dig("username").to_s.strip
    labels = [
      name,
      username,
      role.present? && name.present? ? "#{name} (#{role})" : nil,
      role.present? && username.present? ? "#{username} (#{role})" : nil
    ]

    user = current_user_model
    if user
      user_role = (user.respond_to?(:role) ? user.role : nil).presence || (user.respond_to?(:role_name) ? user.role_name : nil)
      full_name = user.respond_to?(:full_name) ? user.full_name.to_s.strip : ""
      user_name = user.respond_to?(:user_name) ? user.user_name.to_s.strip : ""
      labels.concat([
        full_name,
        user_name,
        user_role.present? && full_name.present? ? "#{full_name} (#{user_role})" : nil,
        user_role.present? && user_name.present? ? "#{user_name} (#{user_role})" : nil
      ])
    end

    labels.compact_blank.uniq
  end

  def hierarchy_label_match_values(label)
    value = label.to_s.strip
    base = value.sub(/\s*\([^)]*\)\s*\z/, "").strip
    [value, base].flat_map do |item|
      [
        normalize_approver_label(item),
        normalize_hierarchy_label(item)
      ]
    end.reject { |item| item.blank? || item.length < 3 }.uniq
  end

  def hierarchy_cluster_incharge_labels_for_record(record)
    hierarchy_level_2_labels_for_record(record).select { |label| cluster_incharge_user_label?(label) || user_record_cluster_incharge_label?(label) }
  end

  def hierarchy_level_2_labels_for_record(record)
    mappings = record.data["level_2_mappings"]
    mappings = mappings.values if mappings.is_a?(Hash)

    labels = Array(mappings).flat_map do |mapping|
      next [] unless mapping.respond_to?(:[])

      collapsed_hierarchy_user_labels(mapping["level_2_user"], mapping["level_3_users"])
    end

    labels = collapsed_hierarchy_user_labels(record.data["level_2_users"].presence || record.data["level_2_user"], record.data["level_3_users"].presence || record.data["level_3_user"]) if labels.blank?
    labels
  end

  def collapsed_hierarchy_user_labels(*values)
    values.flatten.flat_map do |value|
      value.to_s.split(";").flat_map do |segment|
        user_segment = segment.include?("->") ? segment.split("->", 2).last : segment
        user_segment.to_s.split(",")
      end
    end.map(&:strip).compact_blank.uniq
  end

  def cluster_incharge_user_label?(label)
    role_text = label.to_s[/\(([^)]*)\)\s*\z/, 1].to_s
    role_text.downcase.include?("cluster") || label.to_s.downcase.include?("cluster incharge")
  end

  def user_record_cluster_incharge_label?(label)
    return false unless model_ready?(:User)

    normalized_label = normalize_approver_label(label)
    # Build once per request; checking many hierarchy labels must not rescan
    # and normalize every registered user for each label.
    @cluster_role_label_index ||= begin
      @cluster_mapping_users ||= User.order(:first_name, :last_name, :user_name).to_a
      @cluster_mapping_users.each_with_object({}) do |user, index|
        role = (user.respond_to?(:role_name) ? user.role_name : nil).presence ||
          (user.respond_to?(:role) ? user.role : nil)
        next unless role.to_s.downcase.include?("cluster")

        name = (user.respond_to?(:full_name) ? user.full_name : nil).presence ||
          (user.respond_to?(:user_name) ? user.user_name : nil)
        index[normalize_approver_label(name)] = true
        index[normalize_approver_label(user.respond_to?(:user_name) ? user.user_name : nil)] = true
      end
    end
    @cluster_role_label_index.key?(normalized_label)
  end

  def normalize_hierarchy_label(label)
    label.to_s.downcase.gsub(/[^a-z0-9]+/, " ").squish
  end

  def ics_options
    module_record_options("ics-master", "ics_name")
  end

  def module_record_options(module_slug, field_key)
    return [] unless model_ready?(:ModuleEntry)

    field_keys = Array(field_key)
    vrp_form_records_for(module_slug)
      .select { |record| active_module_record?(record) }
      .filter_map do |record|
        label = module_slug == "gram-panchayat-master" ? gram_panchayat_name_from_record(record) : first_present_data(record, *field_keys)
        [label, record.id] if label
      end
      .uniq { |label, _value| label }
      .sort_by { |label, _value| label.to_s.downcase }
  end

  def text_module_record_options(module_slug, field_key)
    return [] unless model_ready?(:ModuleEntry)

    field_keys = Array(field_key)
    vrp_form_records_for(module_slug)
      .select { |record| active_module_record?(record) }
      .flat_map { |record| field_keys.filter_map { |key| record.data[key].presence } }
      .uniq
  end

  def role_management_mappings
    return [] unless model_ready?(:ModuleEntry)

    stakeholder_role_mappings = vrp_form_records_for("stakeholder-role")
      .select { |record| active_module_record?(record) }
      .flat_map do |record|
        stakeholder_role = first_present_data(record, "stakeholder_role").to_s.strip
        [stakeholder_role].compact_blank.map do |stakeholder_role_label|
          {
            stakeholder: first_present_data(record, "stakeholder_category", "stakeholder_name", "stakeholder").to_s.strip,
            stakeholder_role: stakeholder_role,
            stakeholder_role_label: stakeholder_role_label,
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

    role_mappings = vrp_form_records_for("role-management")
      .select { |record| active_module_record?(record) }
      .flat_map do |record|
        role = first_present_data(record, "role", "role_name").to_s.strip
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
            person_type: ""
          }
        end
      end

    user_management_role_mappings = vrp_form_records_for("user-management-role")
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
            person_type: ""
          }
        end
      end

    person_type_mappings = vrp_form_records_for("person-type")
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

  def label_with_registered_name(value, attribute)
    mapping_labels_for_option(value, attribute).first.to_s
  end

  def mapping_labels_for_option(value, attribute)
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
    return [] unless model_ready?(:Vrp)
    return [] unless Vrp.column_names.include?(attribute.to_s)

    Vrp.where(attribute => value).order(updated_at: :desc).filter_map { |vrp| vrp.name.presence }
  end

  def registered_user_names_for_option(attribute, value)
    return [] unless model_ready?(:User)
    return [] unless User.column_names.include?(attribute.to_s)

    User.where(attribute => value).order(updated_at: :desc).filter_map { |user| user.full_name.presence || user.user_name.presence }
  end

  def registered_module_user_names_for_option(attribute, value)
    return [] unless model_ready?(:ModuleEntry)

    key = attribute.to_s
    ModuleEntry
      .where(module_slug: "new-user")
      .order(updated_at: :desc)
      .select { |record| active_module_record?(record) && record.data[key].to_s.strip.casecmp(value.to_s.strip).zero? }
      .filter_map { |record| [record.data["first_name"], record.data["last_name"]].compact_blank.join(" ").presence || record.data["user_name"].presence }
  end

  def location_hierarchy_mappings
    return [] unless model_ready?(:ModuleEntry)

    return @location_hierarchy_mappings if defined?(@location_hierarchy_mappings)

    preload_vrp_form_location_records!

    states = active_records_for_location("state-master").map do |record|
      location_row(record,
        state: first_present_data(record, "state_name"),
        state_code: first_present_data(record, "state_code"))
    end

    districts = active_records_for_location("district-master").map do |record|
      location_row(record,
        state: location_name_from_record(record, "state_name", "state", "state_id", "state_code"),
        state_code: first_present_data(record, "state_code", "state_id"),
        district: first_present_data(record, "district_name"),
        district_code: first_present_data(record, "district_code", "district_id"))
    end

    blocks = active_records_for_location("block-master").map do |record|
      location_row(record,
        state: location_name_from_record(record, "state_name", "state", "state_id", "state_code"),
        state_code: first_present_data(record, "state_code", "state_id"),
        district: location_name_from_record(record, "district_name", "district", "district_id", "district_code"),
        district_code: first_present_data(record, "district_code", "district_id"),
        block: first_present_data(record, "block_name"),
        block_code: first_present_data(record, "block_code", "block_id"))
    end

    gram_panchayats = active_records_for_location("gram-panchayat-master").map do |record|
      location_row(record,
        state: location_name_from_record(record, "state_name", "state", "state_id", "state_code"),
        state_code: first_present_data(record, "state_code", "state_id"),
        district: location_name_from_record(record, "district_name", "district", "district_id", "district_code"),
        district_code: first_present_data(record, "district_code", "district_id"),
        block: location_name_from_record(record, "block_name", "block", "block_id", "block_code"),
        block_code: first_present_data(record, "block_code", "block_id"),
        gram_panchayat: gram_panchayat_name_from_record(record),
        gp_code: first_present_data(record, "gp_code", "gram_code", "gram_panchayat_code", "gram_panchayat_id"))
    end

    villages = active_records_for_location("village-master").map do |record|
      location_row(record,
        state: location_name_from_record(record, "state_name", "state", "state_id", "state_code"),
        state_code: first_present_data(record, "state_code", "state_id"),
        district: location_name_from_record(record, "district_name", "district", "district_id", "district_code"),
        district_code: first_present_data(record, "district_code", "district_id"),
        block: location_name_from_record(record, "block_name", "block", "block_id", "block_code"),
        block_code: first_present_data(record, "block_code", "block_id"),
        gram_panchayat: gram_panchayat_name_from_record(record),
        gp_code: first_present_data(record, "gp_code", "gram_code", "gram_panchayat_code", "gram_panchayat_id"),
        village: first_present_data(record, "village_name", "village", "name"),
        village_code: first_present_data(record, "village_code", "village_id"))
    end

	    lg_directory_rows = active_records_for_location("lg-directory-list").map do |record|
	      location_row(record,
	        state: location_name_from_record(record, "state_name", "state", "state_code"),
	        state_code: first_present_data(record, "state_code"),
	        district: location_name_from_record(record, "district_name", "district", "district_code"),
	        district_code: first_present_data(record, "district_code"),
	        block: location_name_from_record(record, "block_name", "block", "cd_block_name", "block_code"),
	        block_code: first_present_data(record, "block_code", "cd_block_code"),
	        gram_panchayat: gram_panchayat_name_from_record(record),
	        gp_code: first_present_data(record, "gp_code", "gram_code", "gram_panchayat_code"),
	        village: first_present_data(record, "village_name", "village"),
	        village_code: first_present_data(record, "village_code"))
	    end

    @location_hierarchy_mappings = deduplicate_location_rows(states + districts + blocks + gram_panchayats + villages + lg_directory_rows)
  end

  def deduplicate_location_rows(rows)
    rows.uniq do |row|
      %i[state district block gram_panchayat village]
        .map { |key| row[key].to_s.strip.downcase }
    end
  end

  # Asked for several masters at once, the records come back grouped by slug in
  # the order they were asked for. That order is load bearing:
  # gram_panchayat_name_lookup folds these into a code -> label hash where the
  # last write wins, so a code carried by two masters resolves to whichever was
  # read last. Going slug by slug keeps that answer the same whether the batch
  # preload has already run or not - previously the preloaded path grouped by
  # slug while the fallback interleaved every slug by created_at, and the two
  # disagreed. Each slug is still memoized, so a warm preload costs no queries.
  def active_records_for_location(module_slug)
    Array(module_slug)
      .flat_map { |slug| vrp_form_records_for(slug) }
      .select { |record| active_module_record?(record) }
  end

  def preload_vrp_form_location_records!
    @vrp_form_records_by_slug ||= {}
    missing_slugs = LOCATION_HIERARCHY_MODULE_SLUGS.reject { |slug| @vrp_form_records_by_slug.key?(slug) }
    return if missing_slugs.empty?

    missing_slugs.each { |slug| @vrp_form_records_by_slug[slug] = [] }
    records = vrp_location_catalogue_rows(missing_slugs)

    records.each do |module_slug, id, data|
      # The projection is cast to SQL text so PostgreSQL returns only the
      # selected JSON keys. Decode it before the option builders read fields;
      # treating the JSON string as a Hash silently made every location label
      # and parent reference disappear.
      data = JSON.parse(data) if data.is_a?(String)
      # A cache hit can hand back the same Hash instance from MemoryStore.  The
      # form helpers treat data as read-only today; duplicating it here makes
      # that guarantee explicit and prevents a future helper mutation from
      # leaking into a later request.
      @vrp_form_records_by_slug[module_slug] << VrpLocationRecord.new(id, data.deep_dup)
    end
  end

  def vrp_location_catalogue_rows(slugs)
    cache_key = ["vrp/location-catalogue-v2", slugs, vrp_location_catalogue_revision]
    CatalogueReadCache.fetch(vrp_location_catalogue_cache, cache_key,
      version: vrp_location_catalogue_revision, current_version: -> { read_vrp_location_catalogue_revision },
      shared: shared_form_catalogue_cache) do
      ModuleMirror.read_scope(slugs)
        .where.not("COALESCE(LOWER(BTRIM(data::jsonb ->> 'deleted')), '') IN (?)", %w[1 true yes deleted])
        .where.not("COALESCE(LOWER(BTRIM(data::jsonb ->> 'is_deleted')), '') IN (?)", %w[1 true yes deleted])
        .where.not("COALESCE(LOWER(BTRIM(data::jsonb ->> 'discarded')), '') IN (?)", %w[1 true yes deleted])
        .where("COALESCE(BTRIM(data::jsonb ->> 'status'), '') = '' OR LOWER(BTRIM(data::jsonb ->> 'status')) = 'active'")
        .order(created_at: :desc)
        .pluck(:module_slug, :id, Arel.sql(location_option_data_projection))
    end
  end

  def vrp_location_browser_attribute
    return "[]".html_safe unless model_ready?(:ModuleEntry)

    key = ["vrp/location-browser-attribute-v2", vrp_location_catalogue_revision]
    escaped = ReadStageTrace.measure("vrp.location_attribute") do
      CatalogueReadCache.fetch(vrp_location_catalogue_cache, key,
        version: vrp_location_catalogue_revision, current_version: -> { read_vrp_location_catalogue_revision },
        shared: shared_form_catalogue_cache) do
        String.new(ERB::Util.html_escape(ERB::Util.json_escape(location_hierarchy_mappings.to_json)))
      end
    end
    escaped.html_safe
  end

  def vrp_location_catalogue_revision
    return @vrp_location_catalogue_revision if defined?(@vrp_location_catalogue_revision)

    @vrp_location_catalogue_revision = read_vrp_location_catalogue_revision
  end

  def read_vrp_location_catalogue_revision
    version = ModuleRecordReadVersion.read(slugs: LOCATION_HIERARCHY_MODULE_SLUGS)
    return version if version

    ModuleEntry.where(module_slug: LOCATION_HIERARCHY_MODULE_SLUGS)
      .pick(Arel.sql("MD5(COALESCE(STRING_AGG(id::text || ':' || xmin::text || ':' || ctid::text, ',' ORDER BY id), ''))"))
  end

  def vrp_location_catalogue_cache
    Rails.env.test? ? Rails.cache : VRP_LOCATION_MEMORY_CACHE
  end

  def vrp_form_records_for(module_slug)
    @vrp_form_records_by_slug ||= {}
    # Every caller uses active_module_record?, so apply that exact predicate
    # before records (and their JSON payloads) are materialized. This powers
    # the VRP form's location and role dropdowns and previously loaded inactive
    # master records only to discard them in Ruby.
    #
    # Deliberately still module_records, unlike the user form's equivalent.
    # Callers here compare whole records between two code paths and read
    # ActiveRecord's own `attributes`, and vrp_detail_village_index reads its
    # catalogue as `json` rather than `jsonb` to keep the key order of legacy
    # label Hashes that its matcher compares by string form. Serving these from
    # the mirror changes the row's type and that key order, which
    # VrpDetailVillageIndexTest catches. The user form has no such coupling,
    # which is why it reads the mirror and this does not.
    @vrp_form_records_by_slug[module_slug] ||= vrp_form_records_scope(module_slug).to_a
  end

  def vrp_form_records_scope(module_slug)
    ModuleEntry.where(module_slug: module_slug)
      .where.not("COALESCE(LOWER(BTRIM(data::jsonb ->> 'deleted')), '') IN (?)", %w[1 true yes deleted])
      .where.not("COALESCE(LOWER(BTRIM(data::jsonb ->> 'is_deleted')), '') IN (?)", %w[1 true yes deleted])
      .where.not("COALESCE(LOWER(BTRIM(data::jsonb ->> 'discarded')), '') IN (?)", %w[1 true yes deleted])
      .where("COALESCE(BTRIM(data::jsonb ->> 'status'), '') = '' OR LOWER(BTRIM(data::jsonb ->> 'status')) = 'active'")
      .order(created_at: :desc)
  end

  def location_option_data_projection
    quoted_keys = LOCATION_OPTION_DATA_KEYS.map { |key| ActiveRecord::Base.connection.quote(key) }.join(", ")
    # jsonb_each raises on a non-object, and the active-record filters ahead of
    # it use ->>, which tolerates a scalar - so a single malformed data value
    # would 500 the whole Jeevika Jankar form. Guarded the way the rest of the
    # app guards its set returning JSON calls; objects behave exactly as before.
    data = "CASE WHEN jsonb_typeof(data::jsonb) = 'object' THEN data::jsonb ELSE '{}'::jsonb END"
    "(SELECT COALESCE(jsonb_object_agg(key, value), '{}'::jsonb)::text FROM jsonb_each(#{data}) WHERE key IN (#{quoted_keys}))"
  end

  def location_row(record, values)
    row = { id: record.id.to_s }
    values.each { |key, value| row[key] = value.to_s.strip if value.present? }
    row
  end

  def location_block_options
    distinct_lg_directory_values("cd_block_name", "block", "block_name").map { |label| [label, label] }
  end

  def location_option_labels(level, params)
    case level
    when "state"
      distinct_lg_directory_values("state_name", "state")
    when "district"
      return [] if params[:state].blank?

      distinct_lg_directory_values("district_name", "district", state: params[:state])
    when "block"
      return [] if params[:state].blank? || params[:district].blank?

      distinct_lg_directory_values("cd_block_name", "block", "block_name", state: params[:state], district: params[:district])
    when "gram-panchayat"
      return [] if params[:state].blank? || params[:district].blank? || params[:block].blank?

      distinct_lg_directory_values("gram_panchayat_name", "gram_panchayat", "gp_name", "gram_name", "gp_code", "gram_code", state: params[:state], district: params[:district], block: params[:block])
    when "village"
      return [] if params[:state].blank? || params[:district].blank? || params[:block].blank? || params[:gram_panchayat].blank?

      distinct_lg_directory_values("village_name", "village", state: params[:state], district: params[:district], block: params[:block], gram_panchayat: params[:gram_panchayat])
    end
  end

  def distinct_lg_directory_values(*value_keys, **filters)
    key = ["vrp/location-labels-v2", vrp_location_catalogue_revision, value_keys, filters]
    CatalogueReadCache.fetch(vrp_location_catalogue_cache, key,
      version: vrp_location_catalogue_revision, current_version: -> { read_vrp_location_catalogue_revision }) do
      uncached_distinct_lg_directory_values(*value_keys, **filters)
    end.deep_dup
  end

  def uncached_distinct_lg_directory_values(*value_keys, **filters)
    master_slug = case value_keys.first
    when "state_name" then "state-master"
    when "district_name" then "district-master"
    when "cd_block_name" then "block-master"
    when "gram_panchayat_name" then "gram-panchayat-master"
    when "village_name" then "village-master"
    end
    scope = ModuleEntry.where(module_slug: ["lg-directory-list", "village-master", master_slug].compact.uniq)
    scope = scope.where("LOWER(TRIM(COALESCE(data::jsonb ->> 'status', ''))) IN ('', 'active')")
    %w[deleted is_deleted discarded].each do |flag|
      scope = scope.where("LOWER(TRIM(COALESCE(data::jsonb ->> '#{flag}', ''))) NOT IN ('1', 'true', 'yes', 'deleted')")
    end
    filters.each do |name, selected|
      values = location_filter_values(selected)
      next if values.blank?

      keys = location_filter_keys(name)
      clauses = keys.map { |key| "LOWER(TRIM(data::jsonb ->> #{ActiveRecord::Base.connection.quote(key)})) IN (?)" }.join(" OR ")
      scope = scope.where("(#{clauses})", *Array.new(keys.length, values))
    end

    # Some imported directories have the GP name and code columns swapped.
    # Skip code-only candidates before COALESCE so the next name alias can be used.
    expressions = value_keys.map do |key|
      value = "NULLIF(TRIM(data::jsonb ->> #{ActiveRecord::Base.connection.quote(key)}), '')"
      "CASE WHEN #{value} !~ '^[0-9[:space:]./-]+$' THEN #{value} END"
    end
    scope
      .pluck(Arel.sql("DISTINCT COALESCE(#{expressions.join(', ')})"))
      .compact_blank
      .reject { |value| code_like_location_value?(value) }
      .uniq { |value| value.to_s.strip.downcase }
      .sort_by { |value| value.to_s.downcase }
  end

  def location_filter_keys(name)
    {
      state: ["state_name", "state", "state_code"],
      district: ["district_name", "district", "district_code"],
      block: ["cd_block_name", "block", "block_name", "cd_block_code", "block_code"],
      gram_panchayat: ["gram_panchayat", "gram_panchayat_name", "gp_name", "gram_name", "gp_code", "gram_code"]
    }[name.to_sym] || [name.to_s]
  end

  def location_filter_values(selected)
    values = if selected.is_a?(String) && selected.strip.start_with?("[")
      JSON.parse(selected)
    else
      Array(selected)
    end

    values
      .flat_map { |value| value.to_s.split(",") }
      .map { |value| value.to_s.strip.downcase }
      .compact_blank
      .uniq
  rescue JSON::ParserError
    [selected.to_s.strip.downcase].compact_blank
  end

  def location_state_options
    distinct_lg_directory_values("state_name", "state").map { |label| [label, label] }
  end

  def location_district_options
    distinct_lg_directory_values("district_name", "district").map { |label| [label, label] }
  end

  def location_gram_panchayat_options
    distinct_lg_directory_values("gram_panchayat_name", "gram_panchayat", "gp_name", "gram_name", "gp_code", "gram_code").map { |label| [label, label] }
  end

  def location_village_options
    distinct_lg_directory_values("village_name", "village").map { |label| [label, label] }
  end

  def vrp_saved_gp_names(vrp)
    return [] unless vrp

    gp_ids = Array(vrp.gram_panchayat_ids).compact_blank
    return [] if gp_ids.blank?

    records = saved_location_records_by_id(gp_ids)
    gp_ids.map do |id|
      if id.to_s.match?(/\A\d+\z/)
        rec = records[id.to_i]
        rec ? (rec.data["gram_panchayat_name"].presence || rec.data["gram_panchayat"].presence || rec.data["gp_name"].presence || id.to_s) : id.to_s
      else
        id.to_s
      end
    end.compact_blank.uniq
  end

  def vrp_saved_village_names(vrp)
    return [] unless vrp

    village_ids = Array(vrp.village_ids).compact_blank
    return [] if village_ids.blank?

    records = saved_location_records_by_id(village_ids)
    village_ids.map do |id|
      if id.to_s.match?(/\A\d+\z/)
        rec = records[id.to_i]
        rec ? (rec.data["village_name"].presence || rec.data["village"].presence || rec.data["name"].presence || id.to_s) : id.to_s
      else
        id.to_s
      end
    end.compact_blank.uniq
  end

  def saved_location_records_by_id(ids)
    numeric_ids = ids.select { |id| id.to_s.match?(/\A\d+\z/) }
    return {} if numeric_ids.empty?

    # Keep caller order, duplicate removal and the original missing-ID fallback
    # in the name readers. Do not cache records across invocations: a later
    # call in the same request can still observe a saved master edit.
    ModuleEntry.where(id: numeric_ids).index_by(&:id)
  end

  def vrp_saved_location_names(vrp)
    return {} unless vrp

    profile = vrp.vrp_profile
    # The profile stores module_records ids, and the master tables kept those
    # ids as their own primary key, so these resolve against either.
    state_rec = lg_master_record(LgState, "state-master", profile&.state_id)
    district_rec = lg_master_record(LgDistrict, "district-master", profile&.district_id)
    block_rec = lg_master_record(LgBlock, "block-master", profile&.block_id)

    state_name = state_rec ? (state_rec.data["state_name"].presence || state_rec.data["state"]) : (profile&.state_id.to_s.match?(/\A\d+\z/) ? nil : profile&.state_id)
    district_name = district_rec ? (district_rec.data["district_name"].presence || district_rec.data["district"]) : (profile&.district_id.to_s.match?(/\A\d+\z/) ? nil : profile&.district_id)
    block_name = block_rec ? (block_rec.data["cd_block_name"].presence || block_rec.data["block_name"].presence || block_rec.data["block"]) : (profile&.block_id.to_s.match?(/\A\d+\z/) ? nil : profile&.block_id)

    gp_ids = Array(vrp.gram_panchayat_ids).compact_blank
    village_ids = Array(vrp.village_ids).compact_blank

    id_candidates = (gp_ids + village_ids).select { |v| v.to_s.match?(/\A\d+\z/) }
    if id_candidates.any?
      recs = ModuleEntry.where(id: id_candidates).to_a
      state_name ||= recs.filter_map { |r| r.data["state_name"].presence || r.data["state"] }.first
      district_name ||= recs.filter_map { |r| r.data["district_name"].presence || r.data["district"] }.first
      block_name ||= recs.filter_map { |r| r.data["cd_block_name"].presence || r.data["block_name"].presence || r.data["block"] }.first
    end

    name_candidates = (gp_ids + village_ids).reject { |v| v.to_s.match?(/\A\d+\z/) }
    if name_candidates.any? && (state_name.blank? || district_name.blank? || block_name.blank?)
      normalized = name_candidates.map { |n| n.to_s.strip.downcase }
      conn = ActiveRecord::Base.connection
      clauses = %w[gram_panchayat_name gp_name gram_name village_name village].map { |key| "LOWER(TRIM(data::jsonb ->> #{conn.quote(key)})) IN (?)" }
      record = ModuleEntry
        .where(module_slug: %w[lg-directory-list gram-panchayat-master village-master])
        .where("LOWER(TRIM(COALESCE(data::jsonb ->> 'status', ''))) IN ('', 'active')")
        .where("(#{clauses.join(' OR ')})", *Array.new(clauses.length, normalized))
        .first
      if record
        data = record.data.is_a?(Hash) ? record.data : (JSON.parse(record.data) rescue {})
        state_name ||= [data["state_name"], data["state"]].find(&:present?)&.strip
        district_name ||= [data["district_name"], data["district"]].find(&:present?)&.strip
        block_name ||= [data["cd_block_name"], data["block_name"], data["block"]].find(&:present?)&.strip
      end
    end

    {
      state: state_name&.strip,
      district: district_name&.strip,
      block: block_name&.strip
    }
  end

  def gram_panchayat_name_from_record(record)
    direct_name = first_non_code_data(record, "gram_panchayat_name", "gram_panchayat", "gp_name", "gram_name", "name")
    return direct_name if direct_name.present? && !code_like_location_value?(direct_name)

    code = first_present_data(record, "gp_code", "gram_code", "gram_panchayat_code", "gram_panchayat_id", "gram_panchayat", "gram_panchayat_name", "gp_name", "gram_name")
    return direct_name.presence || code if code.blank?

    gram_panchayat_name_lookup[code.to_s.strip.downcase].presence ||
      (direct_name.present? && !code_like_location_value?(direct_name) ? direct_name : nil) ||
      code
  end

  def gram_panchayat_name_lookup
    @gram_panchayat_name_lookup ||= active_records_for_location(["gram-panchayat-master", "lg-directory-list", "village-master"])
      .each_with_object({}) do |record, lookup|
        label = first_non_code_data(record, "gram_panchayat_name", "gram_panchayat", "gp_name", "gram_name", "name")
        next if label.blank? || code_like_location_value?(label)

        %w[gp_code gram_code gram_panchayat_code gram_panchayat_id gram_panchayat gram_panchayat_name gp_name gram_name name].each do |key|
          value = record.data[key].to_s.strip
          lookup[value.downcase] = label if value.present? && code_like_location_value?(value)
        end
      end
  end

  def location_name_from_record(record, *keys)
    first_non_code_data(record, *keys)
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

  def blank_display(value)
    value.presence || ""
  end

  def module_record_label(module_slug, id, field_key)
    return "" if id.blank? || !model_ready?(:ModuleEntry)

    @module_record_labels_cache ||= {}
    cache_key = [module_slug, id, field_key]
    return @module_record_labels_cache[cache_key] if @module_record_labels_cache.key?(cache_key)

    preload_module_record_labels(module_slug, [id])
    record = @module_record_label_records[[module_slug, ModuleEntry.type_for_attribute("id").cast(id)]]
    label = module_record_display_label(module_slug, record, field_key)
    @module_record_labels_cache[cache_key] = label.present? ? label : (id.to_s.match?(/\A\d+\z/) ? "" : id.to_s)
  end

  def module_record_labels(module_slug, ids, field_key)
    preload_module_record_labels(module_slug, ids)
    Array(ids)
      .filter_map { |id| module_record_label(module_slug, id, field_key).presence }
      .join(", ")
  end

  def vrp_detail_location_label(module_slug, primary_id, fallback_ids, field_key)
    preload_module_record_labels(module_slug, [primary_id, *Array(fallback_ids)])
    module_record_label(module_slug, primary_id, field_key).presence ||
      Array(fallback_ids)
        .filter_map { |id| module_record_label(module_slug, id, field_key).presence }
        .first ||
      primary_id.to_s.presence ||
      Array(fallback_ids).reject(&:blank?).first.to_s.presence ||
      ""
  end

  def preload_module_record_labels(module_slug, ids)
    return unless model_ready?(:ModuleEntry)

    @module_record_label_records ||= {}
    id_type = ModuleEntry.type_for_attribute("id")
    missing_ids = Array(ids).reject(&:blank?).map { |id| id_type.cast(id) }.uniq
      .reject { |id| @module_record_label_records.key?([module_slug, id]) }
    return if missing_ids.empty?

    # Nil misses are cached too. Keep the original slug constraint and full
    # selected record data so legacy label fallbacks remain available.
    missing_ids.each { |id| @module_record_label_records[[module_slug, id]] = nil }
    ModuleEntry.where(module_slug: module_slug, id: missing_ids).each do |record|
      @module_record_label_records[[module_slug, record.id]] = record
    end
  end

  def vrp_detail_hierarchy_label(vrp, level)
    saved_value = vrp_saved_location_names(vrp)[level]
    return saved_value if saved_value.present?

    vrp_detail_location_records(vrp).filter_map do |record|
      case level
      when :state
        location_name_from_record(record, "state_name", "state", "state_id", "state_code")
      when :district
        location_name_from_record(record, "district_name", "district", "district_id", "district_code")
      when :block
        location_name_from_record(record, "block_name", "block", "cd_block_name", "block_id", "block_code", "cd_block_code")
      end.presence
    end.first.to_s
  end

  def vrp_detail_location_records(vrp)
    return [] if vrp.blank? || !model_ready?(:ModuleEntry)

    village_ids = Array(vrp.village_ids).reject(&:blank?)
    gram_panchayat_ids = Array(vrp.gram_panchayat_ids).reject(&:blank?)

    return [] if village_ids.empty? && gram_panchayat_ids.empty?

    @detail_location_records_by_selection ||= {}
    key = [village_ids, gram_panchayat_ids]
    records = @detail_location_records_by_selection[key] ||= begin
      village_records = village_ids.empty? ? [] : vrp_detail_village_records(village_ids)
      gram_panchayat_records = gram_panchayat_ids.empty? ? [] : active_records_for_location("gram-panchayat-master").select do |record|
        vrp_detail_location_record_matches?(record, gram_panchayat_ids, "gram-panchayat-master", "gram_panchayat_name")
      end
      village_records + gram_panchayat_records
    end
    records.dup
  end

  def vrp_detail_village_index
    version = vrp_location_catalogue_revision
    key = ["vrp/detail-village-index-v1", version]
    CatalogueReadCache.fetch(vrp_location_catalogue_cache, key,
      version: version, current_version: -> { read_vrp_location_catalogue_revision },
      shared: shared_form_catalogue_cache) do
      index = {}
      # Keep the original single-source ordering rather than interleaving
      # villages with other master modules before resolving duplicate labels.
      #
      # Only the keys the matcher reads are projected, so a 1 kB import blob on
      # every row is never carried into Ruby just to be discarded.
      keys = %w[village_name village name deleted is_deleted discarded status]
        .map { |key| ModuleEntry.connection.quote(key) }.join(", ")
      scope = vrp_detail_village_scope
      projection = Arel.sql(vrp_detail_village_label_projection(scope, keys))
      scope.pluck(:id, projection).each_with_index do |(id, data), position|
        data = JSON.parse(data) if data.is_a?(String)
        record = VrpLocationRecord.new(id, data)
        next unless active_module_record?(record)
        values = [id.to_s, module_record_display_label("village-master", record, "village_name"), first_present_data(record, "name")]
          .map { |value| value.to_s.strip.downcase }.reject(&:blank?).uniq
        entry = [position, id]
        values.each { |value| (index[value] ||= []) << entry }
      end
      index
    end
  end

  # One master row by id. Reads the master's own table when it exists -- the id
  # is its primary key there, where module_records needed the id plus a slug
  # filter. Returns nil for a non-numeric id, as the callers expect.
  def lg_master_record(model, slug, id)
    return nil unless id.to_s.match?(/\A\d+\z/)
    return model.find_by(id: id) if ModuleMirror.covers?(slug)

    ModuleEntry.find_by(module_slug: slug, id: id)
  end

  # The single source behind both the village label index and the hydration
  # that follows it, so the two can never describe different rows.
  def vrp_detail_village_scope
    vrp_form_records_scope("village-master")
  end

  # lg_villages stores `data` as jsonb, where module_records holds it as text.
  # Read the keys the matcher needs out of whichever one this is.
  #
  # The module_records branch casts to `json`, not `jsonb`, on purpose: it
  # preserves the key order of a legacy label Hash, which the matcher compares
  # by its string form. jsonb sorts keys, so a row carrying such a label reads
  # back in a different order -- no row in the farmer master has one, and both
  # the index and the hydration above read the same source either way, but that
  # is the difference between the two branches.
  def vrp_detail_village_label_projection(scope, quoted_keys)
    if scope.klass == LgVillage
      "(SELECT COALESCE(jsonb_object_agg(key, value), '{}'::jsonb) FROM jsonb_each(data) WHERE key IN (#{quoted_keys}))"
    else
      object = "CASE WHEN json_typeof(data::json) = 'object' THEN data::json ELSE '{}'::json END"
      "(SELECT COALESCE(json_object_agg(key, value), '{}'::json) FROM json_each(#{object}) WHERE key IN (#{quoted_keys}))"
    end
  end

  def vrp_detail_village_records(selected_values)
    ReadStageTrace.measure("vrp.detail_villages") do
      values = Array(selected_values).map { |value| value.to_s.strip.downcase }.reject(&:blank?).uniq
      index = vrp_detail_village_index
      ids = values.flat_map { |value| index.fetch(value, []) }.uniq.sort_by(&:first).map(&:last)
      next [] if ids.empty?

      # Hydrate only matches, in the exact original catalogue order. Recheck
      # the original Ruby matcher after hydration, retaining aliases/types and
      # excluding a row whose label changed between the two reads.
      # Hydrated from the same source the index was built from, so the two
      # always describe the same rows.
      records = vrp_detail_village_scope.where(id: ids).index_by(&:id)
      ids.filter_map { |id| records[id] }.select do |record|
        active_module_record?(record) && vrp_detail_location_record_matches?(record, selected_values, "village-master", "village_name")
      end
    end
  end

  def vrp_detail_location_record_matches?(record, selected_values, module_slug, field_key)
    values = Array(selected_values).map { |value| value.to_s.strip }.reject(&:blank?)
    return false if values.blank?

    lookup_values = [
      record.id.to_s,
      module_record_display_label(module_slug, record, field_key),
      first_present_data(record, "name")
    ].map { |value| value.to_s.strip.downcase }.reject(&:blank?)

    (values.map(&:downcase) & lookup_values).any?
  end

  def vrp_type_labels(ids)
    ids = Array(ids).reject(&:blank?)
    return "" if ids.blank?

    if model_ready?(:VrpType)
      labels = VrpType.where(id: ids).pluck(:type_name)
      return labels.join(", ") if labels.any?
    end

    module_record_labels("add-vrp-type", ids, ["jeevika_jankar_type_name", "vrp_type_name"])
  end

  def module_record_display_label(module_slug, record, field_key)
    return "" unless record

    case module_slug
    when "gram-panchayat-master"
      gram_panchayat_name_from_record(record)
    when "village-master"
      first_present_data(record, "village_name", "village", "name")
    else
      Array(field_key).filter_map { |key| record.data[key].presence }.first
    end.to_s
  end

  def update_vrp_active_status!(vrp, active)
    return vrp if vrp.is_active == active

    changed_at = Time.current
    actor = current_app_user || {}
    actor_name = actor["name"].presence || actor["username"].presence || actor["user_name"].presence || "System"

    Vrp.transaction do
      vrp.update_columns(is_active: active, updated_at: changed_at)
      ModuleEntry.create!(module_slug: "vrp-active-status-history", data: {
        "vrp_id" => vrp.id.to_s,
        "status" => active ? "Active" : "Inactive",
        "action_by" => actor_name,
        "action_by_id" => actor["id"].to_s,
        "action_by_type" => actor["record_type"].to_s,
        "action_at" => changed_at.iso8601
      })
    end
    vrp
  end

  def vrp_active_status_history
    @vrp_active_status_history ||= ModuleEntry
      .where(module_slug: "vrp-active-status-history")
      .order(created_at: :desc, id: :desc)
      .each_with_object({}) { |record, rows| rows[record.data["vrp_id"].to_s] ||= record }
  end

  def status_history_time(history)
    return "-" unless history

    value = Time.zone.parse(history.data["action_at"].to_s)
    value.strftime("%d-%m-%Y %I:%M %p")
  rescue ArgumentError, TypeError
    "-"
  end

  def sync_existing_vrp_master_records
    return unless model_ready?(:ModuleEntry)

    records = ModuleEntry.where(module_slug: ["bank-master", "position-type", "add-vrp-type"]).order(:id).to_a
    sync_existing_vrp_bank_masters(records)
    sync_existing_vrp_types(records)
  end

  # Keep the legacy import-on-form-load behavior, but avoid one lookup and
  # potentially one write per master row when opening registration/edit pages.
  def sync_existing_vrp_bank_masters(records)
    return unless model_ready?(:VrpBankMaster)

    desired = records.filter_map do |record|
      next unless record.module_slug == "bank-master"

      name = record.data["bank_name"].to_s.strip
      next if name.blank?

      [name, record]
    end
    return if desired.empty?

    existing = VrpBankMaster.where(name: desired.map(&:first).uniq).order(:id).each_with_object({}) do |bank, result|
      result[bank.name] ||= bank
    end
    desired.each do |name, record|
      active = record.data["status"].to_s != "Inactive"
      bank = existing[name] || VrpBankMaster.new(name: name)
      bank.is_active = active if bank.respond_to?(:is_active=)
      bank.is_deleted = false if bank.respond_to?(:is_deleted=)
      bank.save(validate: false) if bank.new_record? || bank.changed?
      existing[name] = bank
    end
  end

  def sync_existing_vrp_types(records)
    return unless model_ready?(:VrpType)

    desired = records.filter_map do |record|
      case record.module_slug
      when "position-type", "add-vrp-type"
        data = record.data
        name = (data["position_type_name"].presence || data["jeevika_jankar_type_name"].presence || data["vrp_type_name"]).to_s.strip
        [name, record] if name.present?
      end
    end
    return if desired.empty?

    existing = VrpType.where(type_name: desired.map(&:first).uniq).order(:id).each_with_object({}) do |type, result|
      result[type.type_name] ||= type
    end
    desired.each do |name, record|
      active = record.data["status"].to_s != "Inactive"
      type = existing[name] || VrpType.new(type_name: name)
      type.is_active = active if type.respond_to?(:is_active=)
      type.is_deleted = false if type.respond_to?(:is_deleted=)
      type.save(validate: false) if type.new_record? || type.changed?
      existing[name] = type
    end
  end

  def sync_bank_master(record)
    return unless model_ready?(:VrpBankMaster)

    name = record.data["bank_name"].to_s.strip
    return if name.blank?

    bank = VrpBankMaster.find_or_initialize_by(name: name)
    bank.is_active = record.data["status"].to_s != "Inactive" if bank.respond_to?(:is_active=)
    bank.is_deleted = false if bank.respond_to?(:is_deleted=)
    bank.save(validate: false) if bank.new_record? || bank.changed?
  end

  def sync_vrp_type(record)
    return unless model_ready?(:VrpType)

    type_name = (record.data["position_type_name"].presence || record.data["jeevika_jankar_type_name"].presence || record.data["vrp_type_name"]).to_s.strip
    return if type_name.blank?

    vrp_type = VrpType.find_or_initialize_by(type_name: type_name)
    vrp_type.is_active = record.data["status"].to_s != "Inactive" if vrp_type.respond_to?(:is_active=)
    vrp_type.is_deleted = false if vrp_type.respond_to?(:is_deleted=)
    vrp_type.save(validate: false) if vrp_type.new_record? || vrp_type.changed?
  end

  def model_ready?(name)
    klass = name.to_s.safe_constantize
    klass.present? && (!klass.respond_to?(:table_exists?) || klass.table_exists?)
  end
end
