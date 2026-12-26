class AddToNamesToFarmerEntries < ActiveRecord::Migration[8.1]
  def change
    %i[farmer_app_logins farmer_news farmer_videos farmer_faqs].each do |table|
      add_column table, :to_name, :string
    end
  end
end
