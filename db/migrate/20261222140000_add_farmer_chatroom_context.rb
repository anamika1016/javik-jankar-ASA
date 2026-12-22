class AddFarmerChatroomContext < ActiveRecord::Migration[8.1]
  def change
    add_column :farmer_chatrooms, :source_type, :string
    add_column :farmer_chatrooms, :source_id, :bigint
    add_column :farmer_chatrooms, :source_title, :string
    add_column :farmer_chatrooms, :last_sender_type, :string
    add_column :farmer_chatrooms, :last_message_preview, :string
    add_index :farmer_chatrooms, [:last_sender_type, :status, :updated_at], name: "index_farmer_chatrooms_on_reply_queue"
    reversible do |direction|
      direction.up do
        execute <<~SQL
          UPDATE farmer_chatrooms AS rooms
          SET last_sender_type = messages.sender_type,
              last_message_preview = LEFT(messages.body, 180)
          FROM (SELECT DISTINCT ON (farmer_chatroom_id) farmer_chatroom_id, sender_type, body
                FROM farmer_chat_messages ORDER BY farmer_chatroom_id, id DESC) AS messages
          WHERE rooms.id = messages.farmer_chatroom_id
        SQL
      end
    end
  end
end
