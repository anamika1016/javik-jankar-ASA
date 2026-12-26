# Replying to one particular message in the farmer chat, like WhatsApp: which
# message a message quotes. Its own table, so the chat message table is not
# altered.
class CreateFarmerChatMessageReplies < ActiveRecord::Migration[8.1]
  def change
    create_table :farmer_chat_message_replies, if_not_exists: true do |t|
      t.bigint :farmer_chat_message_id, null: false
      t.bigint :reply_to_message_id, null: false
      t.timestamps
    end
    add_index :farmer_chat_message_replies, :farmer_chat_message_id, unique: true, name: "index_farmer_chat_replies_on_message", if_not_exists: true
    add_index :farmer_chat_message_replies, :reply_to_message_id, name: "index_farmer_chat_replies_on_reply_to", if_not_exists: true
  end
end
