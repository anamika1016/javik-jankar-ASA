# A public post can now be a farmer chat message a moderator made public, so
# the post remembers which chat message it came from. Only the new
# farmer_comments table is changed; the chat tables are not touched.
class AddChatMessageToFarmerComments < ActiveRecord::Migration[8.1]
  def change
    add_column :farmer_comments, :farmer_chat_message_id, :bigint, if_not_exists: true
    add_index :farmer_comments, :farmer_chat_message_id, unique: true, if_not_exists: true
  end
end
