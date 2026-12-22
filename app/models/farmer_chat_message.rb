class FarmerChatMessage < ApplicationRecord
  belongs_to :farmer_chatroom, inverse_of: :messages, touch: true
  validates :sender_type, inclusion: { in: %w[farmer staff] }
  validates :sender_name, presence: true
  validates :body, presence: true, length: { maximum: 5000 }
end
