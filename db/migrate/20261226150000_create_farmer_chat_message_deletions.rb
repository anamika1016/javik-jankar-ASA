# "Delete for everyone" in the farmer chat. Which message was deleted, by whom
# and when, kept in its own table so the chat message table is not altered.
class CreateFarmerChatMessageDeletions < ActiveRecord::Migration[8.1]
  def change
    create_table :farmer_chat_message_deletions, if_not_exists: true do |t|
      t.bigint :farmer_chat_message_id, null: false
      t.bigint :farmer_chatroom_id, null: false
      t.string :deleted_by_type, null: false
      t.string :deleted_by_name
      t.timestamps
    end
    add_index :farmer_chat_message_deletions, :farmer_chat_message_id, unique: true, name: "index_farmer_chat_deletions_on_message", if_not_exists: true
    add_index :farmer_chat_message_deletions, :farmer_chatroom_id, name: "index_farmer_chat_deletions_on_room", if_not_exists: true
  end
end
