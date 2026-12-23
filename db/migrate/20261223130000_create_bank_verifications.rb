# Every bank account check the Android apps run through Zoop, with the farmer's
# ASA 360 id, so the web can show who was verified, by whom and what the bank
# answered. Standalone: no module storage, view or trigger depends on it.
class CreateBankVerifications < ActiveRecord::Migration[8.1]
  def change
    create_table :bank_verifications, if_not_exists: true do |t|
      t.string :asa360_id
      t.bigint :farmer_app_login_id
      t.string :farmer_name
      t.string :mobile_no
      t.string :bank_name
      t.string :account_number
      t.string :ifsc
      t.string :account_holder_name
      t.string :relation
      t.boolean :verified, null: false, default: false
      t.string :verification_status
      t.string :bank_ref_no
      t.string :message
      t.string :task_id
      t.string :verified_by_type
      t.string :verified_by_id
      t.string :verified_by_name
      t.string :ip
      t.jsonb :zoop_response, null: false, default: {}
      t.timestamps
    end
    add_index :bank_verifications, :asa360_id, if_not_exists: true
    add_index :bank_verifications, :farmer_app_login_id, if_not_exists: true
    add_index :bank_verifications, :created_at, if_not_exists: true
  end
end
