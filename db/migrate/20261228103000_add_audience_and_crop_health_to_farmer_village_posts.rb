class AddAudienceAndCropHealthToFarmerVillagePosts < ActiveRecord::Migration[8.1]
  def change
    change_column_null :farmer_village_posts, :village_id, true
    change_column_null :farmer_village_posts, :village_name, true
    add_column :farmer_village_posts, :target_level, :string, null: false, default: "village"
    add_column :farmer_village_posts, :state_name, :string
    add_column :farmer_village_posts, :district_name, :string
    add_column :farmer_village_posts, :block_name, :string
    add_column :farmer_village_posts, :category, :string, null: false, default: "agriculture"
    add_column :farmer_village_posts, :crop_name, :string
    add_column :farmer_village_posts, :severity, :string
    add_index :farmer_village_posts, [:target_level, :block_name, :village_id]
  end
end
