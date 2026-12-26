# A farmer chat message deleted for everyone.
class FarmerChatMessageDeletion < ApplicationRecord
  belongs_to :farmer_chat_message
  validates :deleted_by_type, inclusion: { in: %w[farmer staff] }
end
