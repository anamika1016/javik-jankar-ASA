class FarmerChatroom < ApplicationRecord
  belongs_to :farmer_app_login
  has_many :aliases, class_name: "FarmerChatroomAlias", dependent: :destroy
  has_many :messages, -> { order(:id) }, class_name: "FarmerChatMessage", dependent: :destroy, inverse_of: :farmer_chatroom
  validates :subject, presence: true, length: { maximum: 300 }
  validates :farmer_app_login_id, uniqueness: true
  validates :status, inclusion: { in: %w[Open Closed] }
  validates :source_type, inclusion: { in: %w[faq video] }, allow_nil: true

  def reply_pending?
    status == "Open" && pending_messages_count.positive?
  end

  def self.resolve(id, scope: all)
    scope.find_by(id: id) || scope.find(FarmerChatroomAlias.where(original_room_id: id).pick(:farmer_chatroom_id))
  end

  def state_label
    state_name.presence || state_id.presence || "State unavailable"
  end
end
