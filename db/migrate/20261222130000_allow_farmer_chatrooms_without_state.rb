class AllowFarmerChatroomsWithoutState < ActiveRecord::Migration[8.1]
  def up
    change_column_null :farmer_chatrooms, :state_id, true
  end

  def down
    # Do not invent a state or discard support conversations on rollback.
    if select_value("SELECT COUNT(*) FROM farmer_chatrooms WHERE state_id IS NULL").to_i.positive?
      raise ActiveRecord::IrreversibleMigration, "Conversations without a state must be assigned before rollback"
    end
    change_column_null :farmer_chatrooms, :state_id, false
  end
end
