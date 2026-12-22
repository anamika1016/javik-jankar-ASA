class FarmerChatMessage < ApplicationRecord
  belongs_to :farmer_chatroom, inverse_of: :messages, touch: true
  validates :sender_type, inclusion: { in: %w[farmer staff] }
  validates :sender_name, presence: true
  validates :body, presence: true, length: { maximum: 5000 }
  after_create :update_inbox

  private

  def update_inbox
    farmer_chatroom.update_columns(last_sender_type: sender_type, last_message_preview: body.first(180))
  end
end
