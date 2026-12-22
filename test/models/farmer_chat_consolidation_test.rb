require "test_helper"
require Rails.root.join("db/migrate/20261222150000_consolidate_farmer_conversations")

class FarmerChatConsolidationTest < ActiveSupport::TestCase
  test "merging old rooms keeps text media context and old links in the same private conversation" do
    farmer = FarmerAppLogin.create!(full_name: "Same farmer")
    room = FarmerChatroom.create!(farmer_app_login: farmer, subject: "First question")
    room.messages.create!(sender_type: "farmer", sender_name: "Farmer", body: "First question")
    reply = room.messages.create!(sender_type: "staff", sender_name: "Support", body: "Older answer")
    connection = ActiveRecord::Base.connection
    connection.remove_index :farmer_chatrooms, name: "index_farmer_chatrooms_on_unique_farmer"
    old_id = FarmerChatroom.insert_all!([{ farmer_app_login_id: farmer.id, subject: "Lesson", source_type: "video", source_id: 3, source_title: "Women", status: "Open", created_at: Time.current, updated_at: Time.current }]).rows.first.first
    duplicate = FarmerChatroom.find(old_id)
    message = duplicate.messages.create!(sender_type: "farmer", sender_name: "Farmer", body: "More questions")
    file_message = duplicate.messages.create!(sender_type: "farmer", sender_name: "Farmer", body: "", attachments: [{ io: StringIO.new("GIF89a" + "\x01\x00\x01\x00" + "\x00" * 20), filename: "crop.gif", content_type: "image/gif" }])
    file = file_message.attachments.first
    blob = file.blob
    ConsolidateFarmerConversations.new.consolidate_conversations
    connection.add_index :farmer_chatrooms, :farmer_app_login_id, unique: true, name: "index_farmer_chatrooms_on_unique_farmer"
    assert_equal 1, FarmerChatroom.where(farmer_app_login: farmer).count
    assert_equal room.id, FarmerChatroom.resolve(old_id).id
    assert_equal room.id, message.reload.farmer_chatroom_id
    assert_equal [reply.id, message.id, file_message.id], room.messages.where("id >= ?", reply.id).pluck(:id)
    assert_equal "video", message.source_type
    assert_equal "Women", message.source_title
    assert_equal file.id, file_message.reload.attachments.first.id
    assert_equal blob.id, file_message.attachments.first.blob_id
    assert_equal 2, room.reload.pending_messages_count
    assert_equal 1, room.unread_replies_count
  ensure
    blob&.service&.delete(blob.key)
  end
end
