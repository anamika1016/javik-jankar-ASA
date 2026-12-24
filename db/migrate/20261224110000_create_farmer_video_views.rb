# One row per time a farmer plays a video in the app: when, for how long and
# how far, so the web can report who watched which video, how often and how
# much. The app reports progress while playing; a row is keyed by the app's
# session id so repeated reports update the same viewing. Standalone table.
class CreateFarmerVideoViews < ActiveRecord::Migration[8.1]
  def change
    create_table :farmer_video_views, if_not_exists: true do |t|
      t.bigint :farmer_app_login_id, null: false
      t.bigint :farmer_video_id, null: false
      t.string :session_id, null: false
      t.datetime :started_at, null: false
      t.datetime :last_seen_at, null: false
      t.integer :watched_seconds, null: false, default: 0
      t.integer :max_position_seconds, null: false, default: 0
      t.integer :duration_seconds
      t.boolean :completed, null: false, default: false
      t.string :device
      t.string :app_version
      t.string :ip
      t.timestamps
    end
    add_index :farmer_video_views, [:farmer_app_login_id, :session_id], unique: true, name: "index_farmer_video_views_on_farmer_and_session", if_not_exists: true
    add_index :farmer_video_views, [:farmer_video_id, :started_at], name: "index_farmer_video_views_on_video_and_started", if_not_exists: true
    add_index :farmer_video_views, :started_at, if_not_exists: true
  end
end
