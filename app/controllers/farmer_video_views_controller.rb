# Who watched which farmer video, how often, when and for how long. Only an
# admin or a user given the "Video Views" menu in Access Control.
class FarmerVideoViewsController < ApplicationController
  PER_PAGE = 50
  ACCESS_KEY = "video-views".freeze
  TABS = %w[videos farmers views].freeze

  before_action :authorize_video_views

  def index
    load_filters
    @videos_for_filter = FarmerVideo.order(published_at: :desc).pluck(:title, :id)
    @rows = rows_for(@tab)
    @total = @rows.size
    views, farmers, seconds, completed = scope.pick(Arel.sql("COUNT(*), COUNT(DISTINCT farmer_video_views.farmer_app_login_id), COALESCE(SUM(farmer_video_views.watched_seconds), 0), COUNT(*) FILTER (WHERE farmer_video_views.completed)"))
    @summary = { views: views.to_i, farmers: farmers.to_i, minutes: minutes(seconds), completed: completed.to_i }
    @page_rows = @rows.drop((@page - 1) * PER_PAGE).first(PER_PAGE)
  end

  def export
    load_filters
    headers, rows = export_table(@tab, rows_for(@tab))
    send_xlsx(headers: headers, rows: rows, filename: "video-views-#{@tab}-#{Date.current.iso8601}.xlsx", sheet_name: "Video Views")
  end

  private

  def authorize_video_views
    keys = helpers.allowed_sidebar_keys
    return if keys.nil? || keys.include?(ACCESS_KEY)

    redirect_to dashboard_path, alert: "You are not allowed to access this menu."
  end

  def load_filters
    @tab = params[:tab].to_s.presence_in(TABS) || "videos"
    @video_id = params[:video_id].presence&.to_i
    @from = (Date.parse(params[:from].to_s) rescue nil)
    @to = (Date.parse(params[:to].to_s) rescue nil)
    @search = params[:q].to_s.strip
    @page = [params[:page].to_i, 1].max
  end

  def scope
    views = FarmerVideoView.joins(:farmer_app_login, :farmer_video)
    views = views.where(farmer_video_id: @video_id) if @video_id
    views = views.where(started_at: @from.beginning_of_day..) if @from
    views = views.where(started_at: ..@to.end_of_day) if @to
    if @search.present?
      term = "%#{FarmerVideoView.sanitize_sql_like(@search)}%"
      views = views.where("farmer_app_logins.full_name ILIKE :t OR farmer_app_logins.mobile_no ILIKE :t OR farmer_app_logins.village_name ILIKE :t OR farmer_videos.title ILIKE :t", t: term)
    end
    views
  end

  def rows_for(tab)
    case tab
    when "videos"
      scope.group("farmer_videos.id", "farmer_videos.title", "farmer_videos.duration_label", "farmer_videos.state_id", "farmer_videos.state_name")
        .order(Arel.sql("COUNT(*) DESC"))
        .pluck(Arel.sql("farmer_videos.id, farmer_videos.title, farmer_videos.duration_label, farmer_videos.state_id, farmer_videos.state_name, COUNT(*), COUNT(DISTINCT farmer_video_views.farmer_app_login_id), SUM(farmer_video_views.watched_seconds), SUM(CASE WHEN farmer_video_views.completed THEN 1 ELSE 0 END), MAX(farmer_video_views.last_seen_at)"))
        .map { |id, title, duration, state_id, state_name, views, farmers, seconds, completed, last| { video_id: id, title: title, video_state: video_state(state_id, state_name), duration: duration, views: views, farmers: farmers, minutes: minutes(seconds), avg_minutes: minutes(seconds.to_f / [views, 1].max), completed: completed, last_watched: last } }
    when "farmers"
      scope.group("farmer_app_logins.id", "farmer_app_logins.full_name", "farmer_app_logins.mobile_no", "farmer_app_logins.village_name", "farmer_app_logins.state_name", "farmer_videos.id", "farmer_videos.title", "farmer_videos.state_id", "farmer_videos.state_name")
        .order(Arel.sql("MAX(farmer_video_views.last_seen_at) DESC"))
        .pluck(Arel.sql("farmer_app_logins.full_name, farmer_app_logins.mobile_no, farmer_app_logins.village_name, farmer_app_logins.state_name, farmer_videos.title, farmer_videos.state_id, farmer_videos.state_name, COUNT(*), SUM(farmer_video_views.watched_seconds), BOOL_OR(farmer_video_views.completed), MIN(farmer_video_views.started_at), MAX(farmer_video_views.last_seen_at), farmer_app_logins.district_name, farmer_app_logins.block_name, farmer_app_logins.gram_panchayat_name, farmer_app_logins.fco_name, farmer_app_logins.to_name"))
        .map { |name, mobile, village, state, title, video_state_id, video_state_name, times, seconds, completed, first, last, district, block, gram, fco, to| { location: [state, district, block, gram, village, fco, to].compact_blank.join(" / "), farmer: name, mobile: mobile, village: village, state: state, title: title, video_state: video_state(video_state_id, video_state_name), times: times, minutes: minutes(seconds), completed: completed, first_watched: first, last_watched: last } }
    else
      scope.includes(:farmer_app_login, :farmer_video).order(started_at: :desc).limit(20_000).map do |view|
        login = view.farmer_app_login
        { location: helpers.farmer_location_text(login), farmer: login.full_name, mobile: login.mobile_no, village: login.village_name, state: login.state_name,
          title: view.farmer_video.title, video_state: view.farmer_video.state_label, started_at: view.started_at, last_seen_at: view.last_seen_at,
          minutes: view.watched_minutes, percent: view.percent_watched, completed: view.completed, device: view.device }
      end
    end
  end

  def video_state(state_id, state_name)
    state_id.blank? ? FarmerBroadcast::ALL_STATES : state_name.presence || "State ##{state_id}"
  end

  def minutes(seconds)
    (seconds.to_f / 60).round(1)
  end

  def time_text(value)
    value&.in_time_zone&.strftime("%d/%m/%Y %I:%M %p")
  end

  def export_table(tab, rows)
    case tab
    when "videos"
      [["Video", "Video State", "Duration", "Total Views", "Farmers", "Total Minutes", "Avg Minutes / View", "Watched Fully", "Last Watched"],
       rows.map { |r| [r[:title], r[:video_state], r[:duration], r[:views], r[:farmers], r[:minutes], r[:avg_minutes], r[:completed], time_text(r[:last_watched])] }]
    when "farmers"
      [["Farmer", "Mobile", "Village", "Farmer State", "Video", "Video State", "Times Watched", "Total Minutes", "Watched Fully", "First Watched", "Last Watched"],
       rows.map { |r| [r[:farmer], r[:mobile], r[:village], r[:state], r[:title], r[:video_state], r[:times], r[:minutes], r[:completed] ? "Yes" : "No", time_text(r[:first_watched]), time_text(r[:last_watched])] }]
    else
      [["Farmer", "Mobile", "Village", "Farmer State", "Video", "Video State", "Started", "Last Seen", "Minutes Watched", "% Watched", "Watched Fully", "Device"],
       rows.map { |r| [r[:farmer], r[:mobile], r[:village], r[:state], r[:title], r[:video_state], time_text(r[:started_at]), time_text(r[:last_seen_at]), r[:minutes], r[:percent], r[:completed] ? "Yes" : "No", r[:device]] }]
    end
  end
  helper_method :time_text
end
