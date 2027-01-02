# Public Posts: chat messages a moderator made public from the Farmer
# Chatroom, as the farmers see them in the app. Make one private again or
# delete it, open the chat it came from, and unblock blocked farmers.
# Making messages public and blocking happen in the Farmer Chatroom.
# Only an admin or a user given the "Public Posts" menu in Access Control.
class FarmerCommentsController < ApplicationController
  PER_PAGE = 30
  ACCESS_KEY = FarmerChatroomsController::MODERATOR_KEY

  before_action :authorize_moderator
  before_action :load_comment, only: %i[publish unpublish destroy update reply voice photo]

  def index
    @search = params[:q].to_s.strip
    @state_filter = params[:state].to_s.strip
    @video_filter = params[:video_id].to_s.strip
    @page = [params[:page].to_i, 1].max
    scope = FarmerComment.kept.top_level.where(visibility: "public").includes(:farmer_app_login, farmer_chat_message: { farmer_chatroom: :farmer_app_login }).with_attached_voice.with_attached_photos
    scope = scope.left_joins(:farmer_app_login).where(farmer_app_logins: { state_id: @state_filter }) if @state_filter.present?
    scope = scope.where(context_type: "video", context_id: @video_filter) if @video_filter.present?
    if @search.present?
      term = "%#{FarmerComment.sanitize_sql_like(@search)}%"
      scope = scope.where("farmer_comments.body ILIKE :t OR farmer_comments.author_name ILIKE :t OR farmer_comments.context_title ILIKE :t", t: term)
    end
    @total = scope.count
    @comments = scope.order(published_at: :desc, id: :desc).offset((@page - 1) * PER_PAGE).limit(PER_PAGE).to_a
    @replies = FarmerComment.kept.where(visibility: "public", parent_id: @comments.map(&:id)).with_attached_voice.with_attached_photos.order(:id).group_by(&:parent_id)
    @pending_comments = FarmerComment.kept.top_level.where(visibility: "private").includes(:farmer_app_login, farmer_chat_message: { farmer_chatroom: :farmer_app_login }).with_attached_voice.with_attached_photos.order(created_at: :desc, id: :desc).limit(PER_PAGE).to_a
    @pending_replies = FarmerComment.kept.where(visibility: "private", parent_id: @pending_comments.map(&:id)).with_attached_voice.with_attached_photos.order(:id).group_by(&:parent_id)
    @blocked = FarmerCommentBlock.includes(:farmer_app_login).order(created_at: :desc).to_a
    @video_options = FarmerVideo.order(title: :asc).pluck(:title, :id)
  end

  def unpublish
    @comment.unpublish!
    back notice: "Post private kar diya gaya. Ab app mein nahi dikhega."
  end

  def publish
    @comment.publish!(by: moderator_name)
    back notice: "Post app mein public kar diya gaya."
  end

  def destroy
    @comment.soft_delete!(by: moderator_name)
    back notice: "Post hata diya gaya."
  end

  def destroy_all
    count = FarmerComment.kept.update_all(deleted_at: Time.current, deleted_by: moderator_name, updated_at: Time.current)
    redirect_to farmer_comments_path, notice: "#{count} comments delete kar diye gaye."
  end

  def update
    body = params[:body].to_s.strip
    return back(alert: "Comment empty nahi ho sakta.") if body.blank?

    @comment.update!(body: body)
    @comment.farmer_chat_message&.update!(body: body)
    back notice: "Comment edit kar diya gaya."
  end

  def reply
    body = params[:body].to_s.strip
    return redirect_to farmer_comments_path, alert: "Reply empty nahi ho sakta." if body.blank?

    FarmerComment.create!(parent: @comment, thread_farmer_app_login_id: @comment.thread_farmer_app_login_id,
      author_type: "staff", author_name: moderator_name, body: body, visibility: "private",
      context_type: @comment.context_type, context_id: @comment.context_id, context_title: @comment.context_title)
    redirect_to reply_return_path, notice: "Reply save ho gaya. Parent comment public karne ke baad hi farmer app mein dikhega."
  end

  def unblock
    FarmerCommentBlock.where(farmer_app_login_id: params[:farmer_app_login_id]).delete_all
    back notice: "Farmer unblock kar diya gaya."
  end

  def block
    login_id = params[:farmer_app_login_id].presence
    FarmerCommentBlock.find_or_create_by!(farmer_app_login_id: login_id) { |record| record.blocked_by = moderator_name }
    back notice: "Farmer block kar diya gaya. Ab wo comment nahi bhej payega."
  end

  def publish_all
    comments = FarmerComment.kept.where(visibility: "private").order(:id).to_a
    comments.each { |comment| comment.publish!(by: moderator_name) }
    back notice: "#{comments.size} posts/replies app mein public kar diye gaye."
  end

  def voice
    return head :not_found unless @comment.voice.attached?

    send_inline(@comment.voice)
  end

  def photo
    send_inline(@comment.photos.find(params[:photo_id]))
  end

  private

  def authorize_moderator
    keys = helpers.allowed_sidebar_keys
    return if keys.nil? || keys.include?(ACCESS_KEY)

    redirect_to dashboard_path, alert: "You are not allowed to access this menu."
  end

  def load_comment
    @comment = FarmerComment.kept.find(params[:id])
  end

  def send_inline(file)
    response.headers["Cache-Control"] = "private, no-store"
    response.headers["X-Content-Type-Options"] = "nosniff"
    send_data file.download, type: file.content_type, filename: file.filename.to_s, disposition: "inline"
  end

  def moderator_name
    [current_app_user&.dig("name"), current_app_user&.dig("username")].map { |value| value.to_s.strip }.find(&:present?) || "Moderator"
  end

  def back(**flash_values)
    fallback = @comment&.context_type == "video" ? farmer_videos_path(video_id: @comment.context_id) : farmer_comments_path(q: params[:return_q].presence)
    redirect_to(return_to_path || fallback, **flash_values)
  end

  def return_to_path
    value = params[:return_to].to_s
    value if value.start_with?("/") && !value.start_with?("//")
  end

  def reply_return_path
    return farmer_videos_path(video_id: @comment.context_id) if @comment.context_type == "video"

    farmer_comments_path
  end
end
