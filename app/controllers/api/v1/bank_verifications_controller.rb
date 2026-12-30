module Api
  module V1
    # Bank account verification for the Android apps: the app sends the
    # account number and IFSC with the account holder's consent, the server
    # asks Zoop and returns the name the bank holds. Works with a farmer token
    # or a Jeevika Jankar / staff token.
    class BankVerificationsController < ActionController::API
      # Zoop bills every call, so one signed-in person gets this many a day.
      DAILY_LIMIT = 10
      PAGE_SIZE = 100
      IFSC_FORMAT = /\A[A-Z]{4}0[A-Z0-9]{6}\z/
      CONSENT_VALUES = %w[y yes true 1 on].freeze

      def create
        return unless (caller_key = authenticate!)

        account_number = param_value(:account_number, :accountNumber, :account_no).to_s.gsub(/\s/, "")
        ifsc = param_value(:ifsc, :ifsc_code, :ifscCode).to_s.gsub(/\s/, "").upcase
        consent = param_value(:consent, :consent_given, :consentGiven).to_s.downcase

        return render_error("consent_required", "Account holder ki consent ke bina bank verify nahi ho sakta.") unless CONSENT_VALUES.include?(consent)
        return render_error("invalid_account_number", "Account number 9 se 18 digit ka hona chahiye.") unless account_number.match?(/\A\d{9,18}\z/)
        return render_error("invalid_ifsc", "IFSC code sahi nahi hai (jaise SBIN0001234).") unless ifsc.match?(IFSC_FORMAT)
        return render_error("daily_limit_reached", "Aaj ke liye bank verification ki limit poori ho gayi. Kal phir try karein.", status: :too_many_requests) unless within_daily_limit?(caller_key)

        result = ZoopBankVerifier.new(account_number: account_number, ifsc: ifsc).verify
        saved = record_verification(result, account_number: account_number, ifsc: ifsc) unless result.status == :not_configured
        case result.status
        when :not_configured
          render_error("not_configured", result.message, status: :service_unavailable)
        when :error
          render_error("verification_failed", result.message, status: :bad_gateway)
        else
          render json: {
            success: true,
            verified: result.verified,
            account_holder_name: result.name,
            verification_status: result.verification_status,
            bank_ref_no: result.bank_ref_no,
            account_number: account_number,
            ifsc: ifsc,
            message: result.verified ? "Bank account verified." : (result.message.presence || "Bank account verify nahi hua."),
            task_id: result.task_id,
            asa360_id: saved&.asa360_id,
            verification_id: saved&.id
          }, status: :ok
        end
      end

      # The saved bank verifications, newest first, so the app can show the
      # report again after the verify screen is closed. A farmer gets their
      # own; a Jeevika Jankar / staff login gets the ones they verified,
      # optionally for one farmer (farmer_unique_id or mobile_no).
      def index
        return unless authenticate!
        return render(json: { success: true, latest: nil, verifications: [] }) unless BankVerification.ready?

        scope = if @farmer_login
          # The farmer's own checks, and checks a Jeevika Jankar ran for this
          # farmer (matched by the farmer's mobile).
          own = BankVerification.where(farmer_app_login_id: @farmer_login.id)
          mobile = @farmer_login.mobile_no.to_s.strip
          mobile.present? ? own.or(BankVerification.where(mobile_no: mobile)) : own
        else
          BankVerification.where(verified_by_type: @api_user.class.name, verified_by_id: @api_user.id.to_s)
        end
        farmer_id = param_value(:farmer_unique_id, :asa360_id)
        mobile = param_value(:mobile_no, :mobile)
        scope = scope.where(asa360_id: farmer_id) if farmer_id.present?
        scope = scope.where(mobile_no: mobile) if mobile.present?
        total = scope.count
        latest = scope.newest_first.first
        scope = scope.where("bank_verifications.id < ?", params[:before_id].to_i) if params[:before_id].present?
        records = scope.newest_first.limit(PAGE_SIZE).to_a

        render json: { success: true, total: total, latest: latest && report(latest),
          verifications: records.map { |record| report(record) },
          next_before_id: records.size == PAGE_SIZE ? records.last.id : nil }
      end

      private

      def report(record)
        {
          verification_id: record.id, verified: record.verified, status: record.status_label,
          verification_status: record.verification_status, account_holder_name: record.account_holder_name,
          bank_name: record.bank_name, account_number: record.account_number, ifsc: record.ifsc,
          relation: record.relation, asa360_id: record.asa360_id, bank_ref_no: record.bank_ref_no,
          message: record.message, verified_at: record.created_at
        }
      end

      # The person calling, as a rate-limit key; nil after rendering 401.
      def authenticate!
        token = bearer_token
        if token.blank?
          return render_error("missing_token", "Authorization header is missing. Send 'Authorization: Bearer <token>'.", status: :unauthorized)
        end

        @farmer_login = FarmerApiToken.find_login(token)
        return "farmer:#{@farmer_login.id}" if @farmer_login

        @api_user = ApiAuthToken.find_user(token)
        return "#{@api_user.class.name}:#{@api_user.id}" if @api_user

        render_error("invalid_token", "Session expired. Please login again.", status: :unauthorized)
      end

      # Keeps every check Zoop answered, for the Bank Verifications page. A
      # failure to save is logged and never changes what the app is told.
      def record_verification(result, account_number:, ifsc:)
        return unless BankVerification.ready?

        farmer = @farmer_login
        BankVerification.create!(
          asa360_id: asa360_unique_id(farmer),
          farmer_app_login_id: farmer&.id,
          farmer_name: param_value(:farmer_name, :farmerName).presence || farmer&.full_name,
          mobile_no: param_value(:mobile_no, :mobile).presence || farmer&.mobile_no,
          bank_name: param_value(:bank_name, :bankName, :bank, :selected_bank, :selectedBank).presence || BankVerification.bank_name_for_ifsc(ifsc),
          account_number: account_number,
          ifsc: ifsc,
          account_holder_name: result.name,
          relation: param_value(:relation, :account_holder_relation, :relationToFarmer),
          verified: result.verified == true,
          verification_status: result.verification_status.presence || result.status.to_s,
          bank_ref_no: result.bank_ref_no,
          message: result.message.to_s.truncate(250),
          task_id: result.task_id,
          verified_by_type: farmer ? "Farmer" : @api_user&.class&.name,
          verified_by_id: (farmer || @api_user)&.id&.to_s,
          verified_by_name: farmer&.full_name || verifier_name(@api_user),
          ip: request.remote_ip,
          zoop_response: result.response.is_a?(Hash) ? result.response : {}
        )
      rescue StandardError => e
        Rails.logger.error("[Bank verify] could not save verification: #{e.class}: #{e.message}")
        nil
      end

      # The farmer's own ASA 360 unique id, as sent by the app, else read from
      # the ASA register by the farmer's mobile: result.farmer_unique_id. The
      # family's registration_number and the register's row id are not it.
      def asa360_unique_id(farmer)
        sent = param_value(:farmer_unique_id, :farmerUniqueId, :asa360_id, :asa_360_id, :asa360Id)
        return sent if sent.present?
        return if farmer.nil? || farmer.mobile_no.blank?

        lookup = FarmerRegisterLookup.by_mobile(farmer.mobile_no)
        return unless lookup.found?

        record = lookup.farmer.to_h.with_indifferent_access
        same_farmer = farmer.farmer_external_id.blank? || record[:id].blank? || record[:id].to_s == farmer.farmer_external_id.to_s
        return unless same_farmer

        record[:farmer_unique_id].to_s.strip.presence
      rescue StandardError => e
        Rails.logger.warn("[Bank verify] ASA 360 id lookup failed: #{e.class}: #{e.message}")
        nil
      end

      def verifier_name(user)
        return if user.nil?

        %i[name full_name first_name user_name username].each do |attribute|
          value = user.try(attribute).to_s.strip
          return value if value.present?
        end
        nil
      end

      def within_daily_limit?(caller_key)
        key = "bank-verify:#{caller_key}:#{Date.current.iso8601}"
        count = Rails.cache.increment(key, 1, expires_in: 1.day)
        if count.nil?
          Rails.cache.write(key, 1, expires_in: 1.day)
          count = 1
        end
        count <= DAILY_LIMIT
      rescue StandardError => e
        Rails.logger.warn("[Bank verify] limit check failed: #{e.class}: #{e.message}")
        true
      end

      def render_error(error, message, status: :unprocessable_entity)
        render json: { success: false, verified: false, error: error, message: message }, status: status
        nil
      end

      def param_value(*keys)
        merge_json_body_params!
        keys.each do |key|
          value = params[key]
          value = value.to_s.strip unless value.is_a?(TrueClass) || value.is_a?(FalseClass)
          return value.to_s if value.to_s.present?
        end
        nil
      end

      def bearer_token
        header = request.headers["Authorization"].to_s
        return header.delete_prefix("Bearer ").strip if header.start_with?("Bearer ")

        params[:token].presence
      end

      def merge_json_body_params!
        return if @json_body_merged

        @json_body_merged = true
        body = request.raw_post.to_s
        return if body.blank?

        json = JSON.parse(body)
        return unless json.is_a?(Hash)

        json.each { |key, value| params[key] = value if params[key].blank? }
      rescue JSON::ParserError
        nil
      end
    end
  end
end
