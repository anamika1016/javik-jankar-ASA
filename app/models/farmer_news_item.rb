# A news post shown in the Android farmer app.
class FarmerNewsItem < ApplicationRecord
  CONTENT_TYPES = %w[warning event update news].freeze

  validates :content_type, inclusion: { in: CONTENT_TYPES }
  has_many :farmer_news_views, class_name: "FarmerNewsView", dependent: :destroy
  self.table_name = "farmer_news"

  include FarmerBroadcast
  include FarmerBroadcastPush

  before_validation { self.link_url = FarmerBroadcast.normalise_url(link_url) }

  private

  def push_title = title
  def push_body = body.to_s.strip.presence || "Tap to read the latest update."
end
