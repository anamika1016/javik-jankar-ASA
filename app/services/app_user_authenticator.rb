class AppUserAuthenticator
  def self.failure_message(login:, password:, vrp_only: false)
    new(login: login, password: password).failure_message(vrp_only: vrp_only)
  end

  def failure_message(vrp_only: false)
    return "Username and password are required." if @login.blank? && @password.blank?
    return "Username is required." if @login.blank?
    return "Password is required." if @password.blank?

    @diagnosing = true
    account = vrp_only ? authenticate_vrp : authenticate
    return "Username not found. Please check your username." unless account

    if account.is_a?(Vrp)
      return "Your account is inactive. Please contact your administrator." unless account.is_active && !account.is_deleted
      return "Your Jeevika Jankar registration is not Final Approved. Please contact your administrator." unless account.status.to_i == 55
    elsif !self.class.login_allowed?(account)
      return "Your account is inactive. Please contact your administrator."
    end

    "Incorrect password. Please try again."
  ensure
    @diagnosing = false
  end

  def self.login_allowed?(account)
    case account
    when Vrp
      account.is_active == true && account.is_deleted == false && account.status.to_i == 55
    when User
      account.status.to_s.strip.casecmp?("Active")
    when ModuleEntry, ModuleRecord
      data = account.data
      data = JSON.parse(data) if data.is_a?(String)
      data.to_h["status"].to_s.strip.casecmp?("Active")
    else
      false
    end
  end

  def self.authenticate(login:, password:)
    new(login: login, password: password).authenticate
  end

  def self.authenticate_vrp(login:, password:)
    new(login: login, password: password).authenticate_vrp
  end

  def initialize(login:, password:)
    @login = login.to_s.strip
    @password = password.to_s
  end

  def authenticate
    return if @login.blank? || @password.blank?

    login_key = @login.downcase
    raw_login = @login

    user = find_model_user_by_login(User, login_key, raw_login) do |scope|
      scope.where("LOWER(TRIM(status)) = ?", "active")
    end
    return user if user

    vrp = find_model_user_by_login(Vrp, login_key, raw_login) do |scope|
      scope = Vrp.column_names.include?("is_active") ? scope.where(is_active: true) : scope
      scope = scope.where(status: 55)
      Vrp.column_names.include?("is_deleted") ? scope.where(is_deleted: false) : scope
    end
    return vrp if vrp

    find_module_record_user_by_login(login_key, raw_login)
  end

  def authenticate_vrp
    return if @login.blank? || @password.blank?

    login_key = @login.downcase
    raw_login = @login
    find_model_user_by_login(Vrp, login_key, raw_login) do |scope|
      scope = Vrp.column_names.include?("is_active") ? scope.where(is_active: true) : scope
      scope = scope.where(status: 55)
      Vrp.column_names.include?("is_deleted") ? scope.where(is_deleted: false) : scope
    end
  end

  private

  def find_model_user_by_login(model_class, login_key, raw_login)
    return unless authentication_model_ready?(model_class)
    return unless model_class.column_names.include?("password")

    match_clauses = []
    match_clauses << "LOWER(TRIM(user_name)) = :login" if model_class.column_names.include?("user_name")
    match_clauses << "LOWER(TRIM(email)) = :login" if model_class.column_names.include?("email")
    match_clauses << "TRIM(mobile_no) = :raw_login" if model_class.column_names.include?("mobile_no")
    return if match_clauses.empty?

    scope = model_class.all
    scope = yield(scope) if block_given? && !@diagnosing
    scope = scope.where(match_clauses.join(" OR "), login: login_key, raw_login: raw_login)
    @diagnosing ? scope.first : scope.find_by(password: @password)
  rescue StandardError => e
    Rails.logger.warn("Login lookup failed for #{model_class}: #{e.class} - #{e.message}")
    nil
  end

  def find_module_record_user_by_login(login_key, raw_login)
    return unless authentication_model_ready?(ModuleEntry)

    scope = ModuleEntry
      .where(module_slug: "new-user")
      .where(<<~SQL.squish, login: login_key, raw_login: raw_login)
        LOWER(TRIM(data::jsonb ->> 'user_name')) = :login OR
        LOWER(TRIM(data::jsonb ->> 'email')) = :login OR
        TRIM(data::jsonb ->> 'mobile_no') = :raw_login
      SQL
    return scope.first if @diagnosing

    scope.where("LOWER(TRIM(data::jsonb ->> 'status')) = 'active'")
      .find_by("data::jsonb ->> 'password' = ?", @password)
  rescue StandardError => e
    Rails.logger.warn("ModuleRecord login lookup failed: #{e.class} - #{e.message}")
    find_module_record_user_with_legacy_scan(login_key, raw_login)
  end

  # Keep compatibility with any historic row whose data is not valid JSON. The
  # indexed query above is the normal fast path; this only runs for malformed
  # legacy data or a database adapter without PostgreSQL JSON operators.
  def find_module_record_user_with_legacy_scan(login_key, raw_login)
    ModuleEntry.where(module_slug: "new-user").find_each do |record|
      next unless @diagnosing || module_record_active_for_login?(record)
      next unless module_record_login_matches?(record, login_key, raw_login)

      return record if @diagnosing || module_record_value(record, "password").to_s == @password
    end

    nil
  rescue StandardError => e
    Rails.logger.warn("Legacy ModuleRecord login lookup failed: #{e.class} - #{e.message}")
    nil
  end

  def module_record_login_matches?(record, login_key, raw_login)
    [
      module_record_value(record, "user_name").to_s.strip.downcase == login_key,
      module_record_value(record, "email").to_s.strip.downcase == login_key,
      module_record_value(record, "mobile_no").to_s.strip == raw_login
    ].any?
  end

  def module_record_active_for_login?(record)
    self.class.login_allowed?(record)
  end

  def module_record_value(record, key)
    data = record.respond_to?(:data) ? record.data : {}
    data = JSON.parse(data) if data.is_a?(String)
    return unless data.respond_to?(:[])

    data[key] || data[key.to_sym]
  rescue JSON::ParserError
    nil
  end

  def authentication_model_ready?(model_class)
    model_class.present? && model_class.respond_to?(:table_exists?) && model_class.table_exists?
  rescue StandardError
    false
  end
end
