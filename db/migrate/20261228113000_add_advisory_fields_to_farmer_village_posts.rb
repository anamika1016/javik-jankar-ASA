class AddAdvisoryFieldsToFarmerVillagePosts < ActiveRecord::Migration[8.1]
  def change
    add_column :farmer_village_posts, :description, :text
    add_column :farmer_village_posts, :content, :text
    add_column :farmer_village_posts, :pest_name, :string
    add_column :farmer_village_posts, :disease_name, :string
    add_column :farmer_village_posts, :image_url, :string
    add_column :farmer_village_posts, :published_at, :datetime
    add_column :farmer_village_posts, :is_active, :boolean, null: false, default: true
    add_column :farmer_village_posts, :district_id, :string
    add_column :farmer_village_posts, :block_id, :string
  end
end
