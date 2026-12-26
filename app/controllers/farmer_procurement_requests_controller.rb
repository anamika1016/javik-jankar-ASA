class FarmerProcurementRequestsController < ApplicationController
  before_action :authorize_requests

  def index
    @kind = request_kind
    @title = @kind == "seed_purchase" ? "Seed Purchase Requests" : "Sell Crop Requests"
    @page = [params[:page].to_i, 1].max
    filtered = FarmerProcurementRequest.where(request_kind: @kind)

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

  def edit
    @kind = request_kind
    @title = @kind == "seed_purchase" ? "Edit Seed Purchase Request" : "Edit Sell Crop Request"
    @request = request_scope.find(params[:id])
  end

  def update
    @kind = request_kind
    @request = request_scope.find(params[:id])
    if @request.update(request_params)
      redirect_to request_index_path, notice: "Request ##{@request.id} updated."
    else
      @title = @kind == "seed_purchase" ? "Edit Seed Purchase Request" : "Edit Sell Crop Request"
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    request_scope.find(params[:id]).destroy!
    redirect_to request_index_path, notice: "Request deleted."
  end

  private

  def request_kind
    params[:kind].to_s == "crop_sale" || request.path.include?("sell-crop-requests") ? "crop_sale" : "seed_purchase"
  end

  def request_scope
    FarmerProcurementRequest.where(request_kind: request_kind)
  end

  def request_index_path
    request_kind == "crop_sale" ? sell_crop_requests_path : seed_purchase_requests_path
  end

  def request_params
    params.require(:farmer_procurement_request).permit(
      :quantity, :unit, :delivery_location, :additional_note, :quality_grade,
      :expected_price, :state_id, :state_name, :district_name, :block_name,
      :gram_panchayat_name, :village_name
    )
  end

  def authorize_requests
    keys = helpers.allowed_sidebar_keys
    key = params[:kind] == "crop_sale" ? "sell-crop-requests" : "seed-purchase-requests"
    return if keys.nil? || keys.include?(key)

    redirect_to dashboard_path, alert: "You are not allowed to access this menu."
  end
end
