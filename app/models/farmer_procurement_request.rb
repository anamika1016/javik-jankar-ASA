class FarmerProcurementRequest < ApplicationRecord
  LOCATION_FIELDS = %w[state_id district_name block_name gram_panchayat_name village_name].freeze
  LOCATION_LABELS = ["State", "District", "Block", "Gram Panchayat", "Village"].freeze

  belongs_to :farmer_app_login
  has_many_attached :crop_images
  validates :request_kind, inclusion: { in: %w[seed_purchase crop_sale] }
  validates :quantity, numericality: { greater_than: 0, less_than: 100_000_000_000 }
  validates :expected_price, numericality: { greater_than_or_equal_to: 0, less_than: 1_000_000_000_000 }, allow_nil: true
  validates :unit, :delivery_location, presence: true, length: { maximum: 255 }
  validates :additional_note, length: { maximum: 5000 }
  validates :quality_grade, length: { maximum: 255 }
  validates(*LOCATION_FIELDS, :state_name, length: { maximum: 255 })
  validate :validate_images

  def uploads=(files)
    files = Array(files).reject(&:blank?)
    @invalid_upload = files.any? { |file| !file.is_a?(ActionDispatch::Http::UploadedFile) }
    self.crop_images = files unless @invalid_upload
  end

  private

  def validate_images
    errors.add(:crop_images, "must be uploaded image files") if @invalid_upload
    errors.add(:crop_images, "cannot exceed 5 files") if crop_images.size > 5
    crop_images.each do |image|
      errors.add(:crop_images, "must be JPG, PNG or WebP") unless %w[image/jpeg image/png image/webp].include?(image.content_type)
      errors.add(:crop_images, "must be between 1 byte and 10 MB") unless image.byte_size.between?(1, 10.megabytes)
    end
  end
end
