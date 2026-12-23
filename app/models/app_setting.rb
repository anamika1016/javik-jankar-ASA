# Settings changed from the web by an admin, one row per key.
class AppSetting < ApplicationRecord
  validates :key, presence: true, uniqueness: true

  def self.ready?
    table_exists?
  rescue StandardError
    false
  end

  def self.value_for(key)
    return unless ready?

    find_by(key: key.to_s)&.value
  end

  def self.store!(key, value, updated_by: nil)
    setting = find_or_initialize_by(key: key.to_s)
    setting.update!(value: value.to_s, updated_by: updated_by)
    setting
  end
end
