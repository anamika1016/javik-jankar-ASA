class FarmerChatroom < ApplicationRecord
  belongs_to :farmer_app_login
  has_many :messages, -> { order(:id) }, class_name: "FarmerChatMessage", dependent: :destroy, inverse_of: :farmer_chatroom
  validates :subject, presence: true, length: { maximum: 300 }
  validates :state_id, presence: true
  validates :status, inclusion: { in: %w[Open Closed] }
end
