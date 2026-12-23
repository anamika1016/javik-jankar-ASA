# One small key/value table for settings an admin changes from the web, such
# as the Bill Process Deadline day. Standalone: no module storage, view or
# trigger depends on it.
class CreateAppSettings < ActiveRecord::Migration[8.1]
  def change
    create_table :app_settings, if_not_exists: true do |t|
      t.string :key, null: false
      t.text :value
      t.string :updated_by
      t.timestamps
    end
    add_index :app_settings, :key, unique: true, if_not_exists: true
  end
end
