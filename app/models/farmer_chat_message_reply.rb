# Links a farmer chat message to the message it replies to.
class FarmerChatMessageReply < ApplicationRecord
  belongs_to :farmer_chat_message
  belongs_to :reply_to, class_name: "FarmerChatMessage", foreign_key: :reply_to_message_id
end
