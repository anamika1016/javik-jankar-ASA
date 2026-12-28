# One edit of a farmer chat message, with the text it replaced.
class FarmerChatMessageEdit < ApplicationRecord
  belongs_to :farmer_chat_message
  validates :edited_by_type, inclusion: { in: %w[farmer staff] }
end
