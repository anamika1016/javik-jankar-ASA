class FarmerVillagePostsController < ApplicationController
  before_action :authorize_posts
  before_action :load_post, only: %i[edit update destroy]

  def index
    @mode ||= params[:mode].presence || "all"
    @posts = FarmerVillagePost.newest
    @posts = @posts.where(content_type: %w[warning event]) if @mode == "warnings_events"
    @posts = @posts.where(category: %w[pest disease]) if @mode == "pest_disease"
    @posts = @posts.where(village_id: params[:village_id]) if params[:village_id].present?
    @posts = @posts.where(post_type: params[:post_type]) if FarmerVillagePost::TYPES.include?(params[:post_type])
    @posts = @posts.limit(100)
    @post = FarmerVillagePost.new(post_type: "update")
    @post.category = @mode == "pest_disease" ? "pest" : "agriculture"
    @location_values = @post.attributes
    @location_choices = FarmerLocations.options(@location_values)
    @crop_options = FarmerPestCropOptions.all
  end

  def warnings_events
    @mode = "warnings_events"
    index
    render :index
  end

  def pest_disease
    @mode = "pest_disease"
    index
    render :index
  end

  def create
    @mode = params[:mode].presence || "all"
    @post = FarmerVillagePost.new(post_params)
    @post.image_url = store_image(params.dig(:farmer_village_post, :image)) || @post.image_url
    @post.status = "published"
    if @post.save
      redirect_to posts_index_path, notice: "Village agriculture post publish ho gaya."
    else
      @posts = FarmerVillagePost.newest.limit(100)
      @location_values = @post.attributes
      @location_choices = FarmerLocations.options(@location_values)
      @crop_options = FarmerPestCropOptions.all
      render :index, status: :unprocessable_entity
    end
  end

  def update
    if @post.update(post_params)
      redirect_to farmer_village_posts_path, notice: "Post update ho gaya."
    else
      render :edit, status: :unprocessable_entity
    end
  end

  def edit
    @crop_options = FarmerPestCropOptions.all
  end

  def destroy
    @post.destroy!
    redirect_to farmer_village_posts_path, notice: "Post delete ho gaya."
  end

  private
  def authorize_posts
    keys = helpers.allowed_sidebar_keys
    return if keys.nil? || keys.include?("farmer-village-posts") || keys.include?("village-agriculture-posts") || keys.include?(FarmerChatroomsController::MODERATOR_KEY)
    redirect_to dashboard_path, alert: "You are not allowed to access this menu."
  end
  def load_post = @post = FarmerVillagePost.find(params[:id])
  def posts_index_path
    @mode == "warnings_events" ? farmer_village_warnings_events_path :
      (@mode == "pest_disease" ? farmer_pest_disease_path : farmer_village_posts_path)
  end
  # `image` is an upload-only form field, not a FarmerVillagePost column. It
  # is read directly in create#store_image before the record is saved.
  def post_params = params.require(:farmer_village_post).permit(:state_id, :state_name, :district_id, :district_name, :block_id, :block_name, :gram_panchayat_name, :village_id, :village_name, :fco_name, :to_name, :crop_season_name, :crop_type_name, :category, :crop_name, :pest_name, :disease_name, :symptoms, :prevention, :treatment, :recommended_action, :severity, :affected_stage, :valid_until, :description, :content, :image_url, :published_at, :is_active, :content_type, :event_date, :post_type, :title, :body)
  def store_image(upload)
    return if upload.blank? || !upload.respond_to?(:original_filename)
    dir = Rails.root.join("public", "uploads", "farmer_advisories")
    FileUtils.mkdir_p(dir)
    ext = File.extname(upload.original_filename.to_s)
    name = "#{Time.current.to_i}-#{SecureRandom.hex(4)}#{ext}"
    File.binwrite(dir.join(name), upload.read)
    "/uploads/farmer_advisories/#{name}"
  end
end
