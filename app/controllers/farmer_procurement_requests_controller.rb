class FarmerProcurementRequestsController < ApplicationController
  before_action :authorize_requests

  def index
    @kind = params[:kind] == "crop_sale" ? "crop_sale" : "seed_purchase"
    @title = @kind == "seed_purchase" ? "Seed Purchase Requests" : "Sell Crop Requests"
    @page = [params[:page].to_i, 1].max
    @filters = params.permit(*FarmerProcurementRequest::LOCATION_FIELDS).to_h.transform_values { |value| value.to_s.strip }
    scope = FarmerProcurementRequest.where(request_kind: @kind)
    @location_choices = {}
    filtered = scope
    FarmerProcurementRequest::LOCATION_FIELDS.each do |field|
      @location_choices[field] = if field == "state_id"
        filtered.where.not(state_id: [nil, ""]).distinct.pluck(:state_name, :state_id).map { |name, id| [name.presence || id, id] }.sort
      else
        filtered.where.not(field => [nil, ""]).distinct.order(field).pluck(field).map { |value| [value, value] }
      end
      filtered = filtered.where(field => @filters[field]) if @filters[field].present?
    end
    return render json: { success: true, options: @location_choices } if request.format.json?

    @search = params[:q].to_s.strip.first(150)
    if @search.present?
      term = "%#{FarmerProcurementRequest.sanitize_sql_like(@search)}%"
      filtered = filtered.joins(:farmer_app_login).where(
        "farmer_app_logins.full_name ILIKE :term OR farmer_app_logins.mobile_no ILIKE :term OR farmer_procurement_requests.delivery_location ILIKE :term", term: term)
    end
    @total_count = filtered.count
    @summary = {
      farmers: filtered.distinct.count(:farmer_app_login_id),
      today: filtered.where(created_at: Time.current.all_day).count,
      states: filtered.where.not(state_id: [nil, ""]).distinct.count(:state_id)
    }
    @requests = filtered
      .includes(:farmer_app_login).with_attached_crop_images.order(id: :desc).offset((@page - 1) * 50).limit(51).to_a
    @more = @requests.size > 50
    @requests = @requests.first(50)
  end

  private

  def authorize_requests
    keys = helpers.allowed_sidebar_keys
    key = params[:kind] == "crop_sale" ? "sell-crop-requests" : "seed-purchase-requests"
    return if keys.nil? || keys.include?(key)

    redirect_to dashboard_path, alert: "You are not allowed to access this menu."
  end
end
