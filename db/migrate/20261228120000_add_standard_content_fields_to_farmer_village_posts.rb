class AddStandardContentFieldsToFarmerVillagePosts < ActiveRecord::Migration[8.1]
  def change
    add_column :farmer_village_posts, :content_type, :string, null: false, default: "update"
    add_column :farmer_village_posts, :event_date, :datetime
  end
end
