class FarmerFaq < ApplicationRecord
  include FarmerBroadcast
  validates :title, length: { maximum: 300 }
  validates :answer, presence: true, length: { maximum: 10000 }
end
