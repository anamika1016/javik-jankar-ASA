class AddFarmerHealthAdvisoryDetails < ActiveRecord::Migration[8.1]
  def change
    add_column :farmer_village_posts, :symptoms, :text
    add_column :farmer_village_posts, :prevention, :text
    add_column :farmer_village_posts, :treatment, :text
    add_column :farmer_village_posts, :recommended_action, :text
    add_column :farmer_village_posts, :severity, :string
    add_column :farmer_village_posts, :affected_stage, :string
    add_column :farmer_village_posts, :valid_until, :datetime
    add_index :farmer_village_posts, :severity
    add_index :farmer_village_posts, :valid_until
  end
end
