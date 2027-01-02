class AddCropSelectionToFarmerVillagePosts < ActiveRecord::Migration[8.1]
  def change
    add_column :farmer_village_posts, :crop_season_name, :string unless column_exists?(:farmer_village_posts, :crop_season_name)
    add_column :farmer_village_posts, :crop_type_name, :string unless column_exists?(:farmer_village_posts, :crop_type_name)
  end
end
