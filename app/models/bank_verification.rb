# One bank account check made through Zoop from an Android app.
class BankVerification < ApplicationRecord
  belongs_to :farmer_app_login, optional: true

  scope :newest_first, -> { order(created_at: :desc, id: :desc) }

  def self.ready?
    table_exists?
  rescue StandardError
    false
  end

  def status_label
    verified? ? "Verified" : "Not Verified"
  end
end
