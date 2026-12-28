class FarmerVillagePost < ApplicationRecord
  TYPES = %w[warning event update solution news].freeze
  CONTENT_TYPES = %w[warning event update news].freeze
  CATEGORIES = %w[agriculture pest disease prevention treatment].freeze
  TARGET_LEVELS = %w[block village].freeze
  STATUSES = %w[draft published].freeze

  validates :title, presence: true
  validates :body, presence: true, unless: -> { content.present? }
  # Location fields are optional on the admin advisory form. A post may be
  # scoped to a village/block, or intentionally published for the selected
  # state/district (the feed already treats NULL location fields as global).
  validates :post_type, inclusion: { in: TYPES }
  validates :content_type, inclusion: { in: CONTENT_TYPES }
  validates :category, inclusion: { in: CATEGORIES }
  validates :target_level, inclusion: { in: TARGET_LEVELS }
  validates :status, inclusion: { in: STATUSES }
  scope :published, -> { where(status: "published") }
  scope :newest, -> { order(created_at: :desc, id: :desc) }

  before_validation do
    self.body = content.presence || description.presence || body
    self.content_type ||= post_type.presence || "update"
    self.post_type = content_type if CONTENT_TYPES.include?(content_type)
    self.published_at ||= Time.current if is_active
  end

  # The advisory contract exposes content separately; body remains a legacy
  # compatibility column used by older warning/event records.
  def advisory?
    %w[pest disease prevention treatment].include?(category)
  end
end
