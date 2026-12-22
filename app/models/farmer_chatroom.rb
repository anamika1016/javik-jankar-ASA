class FarmerChatroom < ApplicationRecord
  belongs_to :farmer_app_login
  has_many :messages, -> { order(:id) }, class_name: "FarmerChatMessage", dependent: :destroy, inverse_of: :farmer_chatroom
  validates :subject, presence: true, length: { maximum: 300 }
  validates :status, inclusion: { in: %w[Open Closed] }
  validates :source_type, inclusion: { in: %w[faq video] }, allow_nil: true

  def reply_pending?
    status == "Open" && last_sender_type == "farmer"
  end

  def state_label
    state_name.presence || state_id.presence || "State unavailable"
  end
end
