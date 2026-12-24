# Moderation of the farmer app's comment section: make farmers' posts public
# or private, reply (text or voice), delete, and block or unblock a farmer.
# Only an admin or a user given the "Farmer Comments" menu in Access Control.
class FarmerCommentsController < ApplicationController
  PER_PAGE = 30
  ACCESS_KEY = "farmer-comments".freeze

  before_action :authorize_moderator
  before_action :load_comment, only: %i[publish unpublish reply destroy voice]

  def index
    @status = params[:status].to_s.presence_in(%w[private public all]) || "private"
    @search = params[:q].to_s.strip
    @page = [params[:page].to_i, 1].max
    scope = FarmerComment.kept.top_level.includes(:farmer_app_login).with_attached_voice
    scope = scope.where(visibility: @status) unless @status == "all"
    if @search.present?
      term = "%#{FarmerComment.sanitize_sql_like(@search)}%"
      scope = scope.where("farmer_comments.body ILIKE :t OR farmer_comments.author_name ILIKE :t OR farmer_comments.context_title ILIKE :t", t: term)
    end
    # A thread with a new private reply shows under Private too.
    if @status == "private"
      with_private_replies = FarmerComment.kept.where(visibility: "private").where.not(parent_id: nil).select(:parent_id)
      scope = FarmerComment.kept.top_level.includes(:farmer_app_login).with_attached_voice
        .where(id: scope.select(:id)).or(FarmerComment.kept.top_level.where(id: with_private_replies))
    end
    @total = scope.count
    @comments = scope.order(id: :desc).offset((@page - 1) * PER_PAGE).limit(PER_PAGE).to_a
    @replies = FarmerComment.kept.where(parent_id: @comments.map(&:id)).with_attached_voice.order(:id).group_by(&:parent_id)
    @blocked_ids = FarmerCommentBlock.where(farmer_app_login_id: (@comments + @replies.values.flatten).filter_map(&:farmer_app_login_id)).pluck(:farmer_app_login_id).to_set
    @pending_count = FarmerComment.kept.where(visibility: "private", author_type: "farmer").count
    @public_count = FarmerComment.kept.top_level.where(visibility: "public").count
  end

  def publish
    @comment.publish!(by: moderator_name)
    back notice: "Comment public kar diya gaya."
  end

  def unpublish
    @comment.unpublish!
    back notice: "Comment private kar diya gaya."
  end

  # A moderator reply sits under the top-level comment and is visible to the
  # same people: public under a public comment, else only to that farmer.
  def reply
    root = @comment.parent || @comment
    reply = FarmerComment.new(parent: root, author_type: "staff", author_name: moderator_name,
      author_user_id: current_app_user&.dig("id").to_s, thread_farmer_app_login_id: root.thread_farmer_app_login_id,
      context_type: root.context_type, context_id: root.context_id, context_title: root.context_title,
      body: params[:body].to_s.strip, visibility: root.visibility,
      published_at: root.public? ? Time.current : nil, published_by: root.public? ? moderator_name : nil,
      voice_upload: params[:voice].presence)
    if reply.save
      back notice: "Reply bhej diya gaya."
    else
      back alert: reply.errors.full_messages.to_sentence
    end
  end

  def destroy
    @comment.soft_delete!(by: moderator_name)
    back notice: "Comment hata diya gaya."
  end

  def block
    login = FarmerAppLogin.find(params[:farmer_app_login_id])
    FarmerCommentBlock.find_or_create_by!(farmer_app_login_id: login.id) do |block|
      block.blocked_by = moderator_name
      block.reason = params[:reason].to_s.strip.presence
    end
    back notice: "#{login.full_name.presence || 'Farmer'} ko block kar diya gaya."
  end

  def unblock
    FarmerCommentBlock.where(farmer_app_login_id: params[:farmer_app_login_id]).delete_all
    back notice: "Farmer ko unblock kar diya gaya."
  end

  def voice
    return head :not_found unless @comment.voice.attached?

    response.headers["Cache-Control"] = "private, no-store"
    response.headers["X-Content-Type-Options"] = "nosniff"
    send_data @comment.voice.download, type: @comment.voice.content_type, filename: @comment.voice.filename.to_s, disposition: "inline"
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

  def moderator_name
    [current_app_user&.dig("name"), current_app_user&.dig("username")].map { |value| value.to_s.strip }.find(&:present?) || "Moderator"
  end

  def back(**flash_values)
    redirect_to farmer_comments_path(status: params[:return_status].presence, q: params[:return_q].presence), **flash_values
  end
end
