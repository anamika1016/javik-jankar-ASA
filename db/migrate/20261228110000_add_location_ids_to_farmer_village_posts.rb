class AddLocationIdsToFarmerVillagePosts < ActiveRecord::Migration[8.1]
  def change
    add_column :farmer_village_posts, :state_id, :string
    add_column :farmer_village_posts, :gram_panchayat_name, :string
  end
end
