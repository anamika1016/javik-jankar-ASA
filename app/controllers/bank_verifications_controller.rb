# Web list of bank account checks made from the Android apps through Zoop.
# Bank details are sensitive, so only an admin or a user given the "Bank
# Verifications" menu in Access Control may open it.
class BankVerificationsController < ApplicationController
  PER_PAGE = 50
  ACCESS_KEY = "bank-verifications".freeze
  EXPORT_HEADERS = [
    "#", "Date & Time", "ASA 360 ID", "Farmer Name", "Mobile", "Bank Name", "Account Number", "IFSC",
    "Account Holder Name (Bank)", "Relation", "Status", "Bank Ref No", "Message", "Verified By", "Verified By Type", "Zoop Task ID"
  ].freeze

  before_action :authorize_bank_verifications

  def index
    load_filters
    scope = filtered_scope
    @total_count = scope.count
    @verified_count = scope.where(verified: true).count
    @total_pages = [(@total_count / PER_PAGE.to_f).ceil, 1].max
    @records = scope.includes(:farmer_app_login).offset((@page - 1) * PER_PAGE).limit(PER_PAGE).to_a
  end

  def export
    load_filters
    records = filtered_scope.limit(20_000).to_a
    send_xlsx(
      headers: EXPORT_HEADERS,
      rows: records.each_with_index.map { |record, index| export_row(record, index) },
      filename: "bank-verifications-#{Date.current.iso8601}.xlsx",
      sheet_name: "Bank Verifications"
    )
  end

  private

  def authorize_bank_verifications
    keys = helpers.allowed_sidebar_keys
    return if keys.nil? || keys.include?(ACCESS_KEY)

    redirect_to dashboard_path, alert: "You are not allowed to access this menu."
  end

  def load_filters
    @search = params[:q].to_s.strip
    @status = params[:status].to_s.strip.presence_in(%w[verified not_verified])
    @page = [params[:page].to_i, 1].max
  end

  def filtered_scope
    return BankVerification.none unless BankVerification.ready?

    scope = BankVerification.newest_first
    scope = scope.where(verified: true) if @status == "verified"
    scope = scope.where(verified: false) if @status == "not_verified"
    if @search.present?
      term = "%#{BankVerification.sanitize_sql_like(@search)}%"
      scope = scope.where(
        "asa360_id ILIKE :t OR farmer_name ILIKE :t OR mobile_no ILIKE :t OR account_number ILIKE :t OR " \
        "ifsc ILIKE :t OR account_holder_name ILIKE :t OR bank_name ILIKE :t OR verified_by_name ILIKE :t", t: term
      )
    end
    scope
  end

  def export_row(record, index)
    [
      index + 1, record.created_at.in_time_zone.strftime("%d/%m/%Y %I:%M %p"), record.asa360_id, record.farmer_name,
      record.mobile_no, record.bank_name, record.account_number, record.ifsc, record.account_holder_name,
      record.relation, record.status_label, record.bank_ref_no, record.message, record.verified_by_name,
      record.verified_by_type, record.task_id
    ]
  end
end
