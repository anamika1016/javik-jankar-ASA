class CreateFarmerSupport < ActiveRecord::Migration[8.1]
  def change
    create_table :farmer_faqs do |t|
      t.string :title, null: false
      t.text :answer, null: false
      t.string :state_id
      t.string :state_name
      t.string :status, null: false, default: "Active"
      t.datetime :published_at, null: false
      t.string :created_by
      t.timestamps
    end
    add_index :farmer_faqs, [:status, :state_id, :published_at]

    create_table :farmer_chatrooms do |t|
      t.references :farmer_app_login, null: false, foreign_key: true
      t.string :subject, null: false
      t.string :state_id, null: false
      t.string :state_name
      t.string :status, null: false, default: "Open"
      t.timestamps
    end
    add_index :farmer_chatrooms, [:state_id, :id]
    create_table :farmer_chat_messages do |t|
      t.references :farmer_chatroom, null: false, foreign_key: true
      t.string :sender_type, null: false
      t.string :sender_name, null: false
      t.text :body, null: false
      t.timestamps
    end
  end
end
