class AddFarmerAudiencesAndNewsViews < ActiveRecord::Migration[8.1]
  def change
    add_column :farmer_app_logins, :gram_panchayat_name, :string
    %i[farmer_news farmer_videos farmer_faqs].each do |table|
      %i[district_name block_name gram_panchayat_name village_name fco_name].each do |column|
        add_column table, column, :string
      end
    end
    create_table :farmer_news_views do |t|
      t.references :farmer_app_login, null: false, foreign_key: true
      t.references :farmer_news_item, null: false, foreign_key: { to_table: :farmer_news }
      t.string :session_id, null: false, limit: 100
      t.datetime :viewed_at, null: false
      t.string :device
      t.string :app_version
      t.timestamps
    end
    add_index :farmer_news_views, [:farmer_app_login_id, :session_id], unique: true
    add_index :farmer_news_views, :viewed_at
  end
end
