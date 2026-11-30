class IndexNativeModuleHistoryReads < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  INDEXES = {
    module_bill_approval_histories: ["index_bill_history_on_native_bill_order", "(data ->> 'bill_id'), created_at, id"],
    module_vrp_approval_histories: ["index_vrp_history_on_native_owner_order", "(data ->> 'vrp_id'), created_at, id"]
  }.freeze

  def up
    INDEXES.each do |table, (name, expression)|
      add_index table, expression, name: name, algorithm: :concurrently, if_not_exists: true
    end
  end

  def down
    INDEXES.each do |table, (name, _)|
      remove_index table, name: name, algorithm: :concurrently, if_exists: true
    end
  end
end
