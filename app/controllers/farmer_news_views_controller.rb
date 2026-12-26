class FarmerNewsViewsController < ApplicationController
  PER_PAGE = 50
  before_action :authorize_news_views
  helper_method :report_filters

  def index
    load_filters
    @news_options = FarmerNewsItem.order(published_at: :desc).pluck(:title, :id)
    @total_views = scope.count
    @farmers_count = scope.distinct.count(:farmer_app_login_id)
    records = report_scope
    @total_count = @tab == "views" ? records.count : records.except(:select, :order).count.size
    @total_pages = [(@total_count / PER_PAGE.to_f).ceil, 1].max
    @records = records.offset((@page - 1) * PER_PAGE).limit(PER_PAGE)
  end

  def export
    load_filters
    rows = report_scope.limit(20_000).map do |row|
      if @tab == "views"
        login = row.farmer_app_login
        [row.farmer_news_item.title, login.full_name, login.masked_mobile,
          *FarmerLocations::FORM_FIELDS.drop(1).map { |field| login.public_send(field) }, login.state_name, row.viewed_at, row.device]
      else
        [row.report_title, row.try(:report_farmer), row.view_count, row.last_viewed_at]
      end
    end
    headers = @tab == "views" ? ["News", "Farmer", "Mobile", *FarmerLocations::LABELS.drop(1).first(4), "State", "Viewed At", "Device"] : ["News", "Farmer", "Views", "Last Viewed"]
    send_xlsx(headers: headers, rows: rows, filename: "news-views-#{@tab}-#{Date.current}.xlsx", sheet_name: "News Views")
  end

  private

  # News readership belongs to the same staff permission as publishing news.
  def authorize_news_views
    keys = helpers.allowed_sidebar_keys
    return if keys.nil? || keys.include?("farmer-news") || keys.include?("news-views")

    redirect_to dashboard_path, alert: "You are not allowed to access this menu."
  end

  def load_filters
    @tab = params[:tab].to_s.presence_in(%w[news farmers views]) || "news"
    @page = [params[:page].to_i, 1].max
    @news_id = params[:news_id].presence
    @from = (Date.parse(params[:from].to_s) rescue nil)
    @to = (Date.parse(params[:to].to_s) rescue nil)
    @search = params[:q].to_s.strip
  end

  def report_filters
    { tab: @tab, news_id: @news_id, from: @from, to: @to, q: @search }
  end

  def scope
    records = FarmerNewsView.joins(:farmer_app_login, :farmer_news_item)
    records = records.where(farmer_news_item_id: @news_id) if @news_id
    records = records.where(viewed_at: @from.beginning_of_day..) if @from
    records = records.where(viewed_at: ..@to.end_of_day) if @to
    if @search.present?
      term = "%#{FarmerNewsView.sanitize_sql_like(@search)}%"
      records = records.where("farmer_app_logins.full_name ILIKE :term OR farmer_app_logins.mobile_no ILIKE :term OR farmer_news.title ILIKE :term", term: term)
    end
    records
  end

  def report_scope
    return scope.includes(:farmer_app_login, :farmer_news_item).order(viewed_at: :desc, id: :desc) if @tab == "views"

    records = scope.group("farmer_news.id", "farmer_news.title")
      .select("farmer_news.id AS news_id, farmer_news.title AS report_title, COUNT(*) AS view_count, MAX(farmer_news_views.viewed_at) AS last_viewed_at")
    if @tab == "farmers"
      records = records.group("farmer_app_logins.id", "farmer_app_logins.full_name")
        .select("farmer_app_logins.full_name AS report_farmer")
    end
    records.order(Arel.sql("COUNT(*) DESC, MAX(farmer_news_views.viewed_at) DESC"))
  end
end
