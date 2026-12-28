# Edits of farmer chat messages, like WhatsApp's "edited": what the text was
# before, who changed it and when. Its own table, so the chat message table
# is not altered.
class CreateFarmerChatMessageEdits < ActiveRecord::Migration[8.1]
  def change
    create_table :farmer_chat_message_edits, if_not_exists: true do |t|
      t.bigint :farmer_chat_message_id, null: false
      t.bigint :farmer_chatroom_id, null: false
      t.text :previous_body, null: false, default: ""
      t.string :edited_by_type, null: false
      t.string :edited_by_name
      t.timestamps
    end
    add_index :farmer_chat_message_edits, :farmer_chat_message_id, name: "index_farmer_chat_edits_on_message", if_not_exists: true
    add_index :farmer_chat_message_edits, :farmer_chatroom_id, name: "index_farmer_chat_edits_on_room", if_not_exists: true
  end
end
