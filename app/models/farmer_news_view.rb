class FarmerNewsView < ApplicationRecord
  belongs_to :farmer_app_login
  belongs_to :farmer_news_item
  validates :session_id, presence: true, length: { maximum: 100 }
  validates :viewed_at, presence: true
end
