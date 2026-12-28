class CreateFarmerVillagePosts < ActiveRecord::Migration[8.1]
  def change
    create_table :farmer_village_posts do |t|
      t.string :village_id, null: false
      t.string :village_name, null: false
      t.string :post_type, null: false, default: "update"
      t.string :title, null: false
      t.text :body, null: false
      t.datetime :event_at
      t.string :location
      t.string :status, null: false, default: "published"
      t.bigint :created_by_id
      t.string :created_by_type
      t.timestamps
    end
    add_index :farmer_village_posts, [:village_id, :status, :created_at]
    add_index :farmer_village_posts, :post_type
  end
end
