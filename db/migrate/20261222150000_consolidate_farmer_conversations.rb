class ConsolidateFarmerConversations < ActiveRecord::Migration[8.1]
  def up
    add_column :farmer_chatrooms, :pending_messages_count, :integer, null: false, default: 0
    add_column :farmer_chatrooms, :unread_replies_count, :integer, null: false, default: 0
    add_column :farmer_chat_messages, :topic, :string
    add_column :farmer_chat_messages, :source_type, :string
    add_column :farmer_chat_messages, :source_id, :bigint
    add_column :farmer_chat_messages, :source_title, :string
    create_table :farmer_chatroom_aliases do |t|
      t.bigint :original_room_id, null: false
      t.references :farmer_chatroom, null: false, foreign_key: true
    end
    add_index :farmer_chatroom_aliases, :original_room_id, unique: true
    consolidate_conversations
    add_index :farmer_chatrooms, :farmer_app_login_id, unique: true, name: "index_farmer_chatrooms_on_unique_farmer"
    add_index :farmer_chat_messages, [:farmer_chatroom_id, :id], name: "index_farmer_chat_messages_on_timeline"
  end

  def consolidate_conversations
    # Keep message ids and Active Storage ownership intact. Old app/deep links
    # continue to resolve through aliases rather than losing chat history.
    execute <<~SQL
      UPDATE farmer_chat_messages AS messages
      SET topic = rooms.subject, source_type = rooms.source_type,
          source_id = rooms.source_id, source_title = rooms.source_title
      FROM farmer_chatrooms AS rooms WHERE rooms.id = messages.farmer_chatroom_id;

      INSERT INTO farmer_chatroom_aliases (original_room_id, farmer_chatroom_id)
      SELECT rooms.id, canonical.id FROM farmer_chatrooms rooms
      JOIN (SELECT farmer_app_login_id, MIN(id) AS id FROM farmer_chatrooms GROUP BY farmer_app_login_id) canonical
      ON rooms.farmer_app_login_id = canonical.farmer_app_login_id
      WHERE rooms.id <> canonical.id;

      UPDATE farmer_chat_messages AS messages SET farmer_chatroom_id = aliases.farmer_chatroom_id
      FROM farmer_chatroom_aliases aliases WHERE messages.farmer_chatroom_id = aliases.original_room_id;

      DELETE FROM farmer_chatrooms WHERE id IN (SELECT original_room_id FROM farmer_chatroom_aliases);

      UPDATE farmer_chatrooms rooms SET last_sender_type = latest.sender_type,
          subject = COALESCE(latest.topic, rooms.subject), source_type = latest.source_type,
          source_id = latest.source_id, source_title = latest.source_title,
          last_message_preview = COALESCE(NULLIF(LEFT(latest.body, 180), ''), 'Media message'),
          updated_at = GREATEST(rooms.updated_at, latest.created_at),
          status = CASE WHEN latest.sender_type = 'farmer' THEN 'Open' ELSE rooms.status END
      FROM (SELECT DISTINCT ON (farmer_chatroom_id) farmer_chatroom_id, sender_type, body, created_at, topic, source_type, source_id, source_title
            FROM farmer_chat_messages ORDER BY farmer_chatroom_id, id DESC) latest
      WHERE latest.farmer_chatroom_id = rooms.id;

      UPDATE farmer_chatrooms rooms SET pending_messages_count = (
        SELECT COUNT(*) FROM farmer_chat_messages m WHERE m.farmer_chatroom_id = rooms.id
        AND m.sender_type = 'farmer' AND m.id > COALESCE((SELECT MAX(s.id) FROM farmer_chat_messages s
          WHERE s.farmer_chatroom_id = rooms.id AND s.sender_type = 'staff'), 0)),
        unread_replies_count = (SELECT COUNT(*) FROM farmer_chat_messages s
          WHERE s.farmer_chatroom_id = rooms.id AND s.sender_type = 'staff');
    SQL
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "Merged conversations preserve message history and cannot be split automatically"
  end
end
