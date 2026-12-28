class AddContentTypeToFarmerNews < ActiveRecord::Migration[8.1]
  def change
    add_column :farmer_news, :content_type, :string, null: false, default: "news"
    add_index :farmer_news, :content_type
  end
end
