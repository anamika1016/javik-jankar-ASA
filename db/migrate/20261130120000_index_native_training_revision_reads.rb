class IndexNativeTrainingRevisionReads < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    add_index :module_training_edit_requests, "(data ->> 'record_id'), id DESC",
      name: "index_training_edits_on_native_record_latest", include: [:status], algorithm: :concurrently, if_not_exists: true
  end

  def down
    remove_index :module_training_edit_requests, name: "index_training_edits_on_native_record_latest",
      algorithm: :concurrently, if_exists: true
  end
end
