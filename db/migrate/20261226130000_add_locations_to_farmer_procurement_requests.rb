class AddLocationsToFarmerProcurementRequests < ActiveRecord::Migration[8.1]
  def up
    %i[state_id state_name district_name block_name gram_panchayat_name village_name].each do |field|
      add_column :farmer_procurement_requests, field, :string
    end
    add_index :farmer_procurement_requests, [:request_kind, :state_id, :district_name], name: "index_procurement_requests_on_kind_and_location"
    execute <<~SQL
      UPDATE farmer_procurement_requests AS requests
      SET state_id = logins.state_id, state_name = logins.state_name,
          district_name = logins.district_name, block_name = logins.block_name,
          gram_panchayat_name = logins.gram_panchayat_name, village_name = logins.village_name
      FROM farmer_app_logins AS logins
      WHERE requests.farmer_app_login_id = logins.id
    SQL
  end

  def down
    remove_index :farmer_procurement_requests, name: "index_procurement_requests_on_kind_and_location"
    %i[state_id state_name district_name block_name gram_panchayat_name village_name].each do |field|
      remove_column :farmer_procurement_requests, field
    end
  end
end
