require "net/http"
require "uri"
require "json"
require "securerandom"

# Verifies a bank account with Zoop's Bank Account Verification (lite) API and
# returns the name the bank holds for it. The Zoop keys stay on the server:
# ZOOP_APP_ID and ZOOP_API_KEY in the environment (ZOOP_BAV_URL optional).
class ZoopBankVerifier
  DEFAULT_URL = "https://live.zoop.one/api/v1/in/financial/bav/lite".freeze
  TIMEOUT_SECONDS = 30
  CONSENT_TEXT = "I hereby declare my consent agreement for fetching my information via ZOOP API".freeze

  Result = Struct.new(:status, :verified, :name, :verification_status, :bank_ref_no, :message, :task_id, :response, keyword_init: true)

  def self.configured?
    ENV["ZOOP_APP_ID"].to_s.strip.present? && ENV["ZOOP_API_KEY"].to_s.strip.present?
  end

  def initialize(account_number:, ifsc:)
    @account_number = account_number
    @ifsc = ifsc
  end

  def verify
    return Result.new(status: :not_configured, verified: false, message: "Bank verification is not configured on the server.") unless self.class.configured?

    task_id = SecureRandom.uuid
    response = post(task_id)
    body = JSON.parse(response.body.to_s) rescue {}
    result = body["result"].is_a?(Hash) ? body["result"] : {}
    reason = body.dig("metadata", "reason_message").presence || body["response_message"].presence

    unless response.is_a?(Net::HTTPSuccess) && body["success"] == true
      Rails.logger.warn("[Zoop BAV] #{masked_account} #{@ifsc} failed: HTTP #{response.code} #{body['response_code']} #{reason}")
      # Zoop answers a bad account with a 4xx and a reason; that is a result for
      # the farmer, not a server fault.
      status = response.code.to_i.between?(400, 499) && reason.present? && response.code.to_i != 401 && response.code.to_i != 403 ? :not_verified : :error
      return Result.new(status: status, verified: false, message: reason || "Bank verification failed. Please try again.", task_id: task_id, response: body)
    end

    verified = result["verification_status"].to_s.casecmp("VERIFIED").zero?
    Result.new(
      status: verified ? :verified : :not_verified,
      verified: verified,
      name: result["beneficiary_name"].to_s.strip.presence,
      verification_status: result["verification_status"],
      bank_ref_no: result["bank_ref_no"],
      message: result["transaction_remark"].presence || reason,
      task_id: task_id,
      response: body
    )
  rescue StandardError => e
    Rails.logger.error("[Zoop BAV] #{masked_account} error: #{e.class} #{e.message}")
    Result.new(status: :error, verified: false, message: "Bank verification service is not reachable. Please try again.")
  end

  private

  def post(task_id)
    uri = URI.parse(ENV["ZOOP_BAV_URL"].to_s.strip.presence || DEFAULT_URL)
    request = Net::HTTP::Post.new(uri)
    request["app-id"] = ENV["ZOOP_APP_ID"].to_s.strip
    request["api-key"] = ENV["ZOOP_API_KEY"].to_s.strip
    request["Content-Type"] = "application/json"
    request.body = {
      mode: "sync",
      data: { account_number: @account_number, ifsc: @ifsc, consent: "Y", consent_text: CONSENT_TEXT },
      task_id: task_id
    }.to_json

    Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https",
      open_timeout: TIMEOUT_SECONDS, read_timeout: TIMEOUT_SECONDS) { |http| http.request(request) }
  end

  def masked_account
    "XXXX#{@account_number.to_s[-4..]}"
  end
end
