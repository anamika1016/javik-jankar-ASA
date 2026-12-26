class CreateFarmerProcurementRequests < ActiveRecord::Migration[7.1]
  def change
    create_table :farmer_procurement_requests do |t|
      t.references :farmer_app_login, null: false, foreign_key: true
      t.string :request_kind, null: false
      t.decimal :quantity, precision: 14, scale: 3, null: false
      t.string :unit, null: false
      t.string :delivery_location, null: false
      t.text :additional_note
      t.string :quality_grade
      t.decimal :expected_price, precision: 14, scale: 2
      t.jsonb :catalogue_details, null: false, default: {}
      t.string :status, null: false, default: "Submitted"
      t.timestamps
    end
    add_index :farmer_procurement_requests, [:request_kind, :id]
  end
end
