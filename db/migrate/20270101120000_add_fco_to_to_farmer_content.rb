class AddFcoToToFarmerContent < ActiveRecord::Migration[8.1]
  def change
    %i[farmer_news farmer_videos farmer_village_posts].each do |table|
      add_column table, :fco_name, :string unless column_exists?(table, :fco_name)
      add_column table, :to_name, :string unless column_exists?(table, :to_name)
    end
  end
end
