# A YouTube-style comment section for the farmer app. A farmer's comment or
# question stays private (seen only by them and the moderators) until a
# moderator makes it public. Moderators can also block a farmer from posting.
# Standalone tables: the existing farmer chat is not touched.
class CreateFarmerComments < ActiveRecord::Migration[8.1]
  def change
    create_table :farmer_comments, if_not_exists: true do |t|
      t.bigint :farmer_app_login_id
      t.bigint :thread_farmer_app_login_id
      t.bigint :parent_id
      t.string :author_type, null: false
      t.string :author_name, null: false
      t.string :author_user_id
      t.string :context_type
      t.bigint :context_id
      t.string :context_title
      t.text :body, null: false, default: ""
      t.string :visibility, null: false, default: "private"
      t.datetime :published_at
      t.string :published_by
      t.datetime :deleted_at
      t.string :deleted_by
      t.timestamps
    end
    add_index :farmer_comments, [:context_type, :context_id, :visibility], name: "index_farmer_comments_on_context", if_not_exists: true
    add_index :farmer_comments, :parent_id, if_not_exists: true
    add_index :farmer_comments, :farmer_app_login_id, if_not_exists: true
    add_index :farmer_comments, :thread_farmer_app_login_id, if_not_exists: true
    add_index :farmer_comments, :created_at, if_not_exists: true

    create_table :farmer_comment_blocks, if_not_exists: true do |t|
      t.bigint :farmer_app_login_id, null: false
      t.string :blocked_by
      t.string :reason
      t.timestamps
    end
    add_index :farmer_comment_blocks, :farmer_app_login_id, unique: true, if_not_exists: true
  end
end
