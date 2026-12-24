# A farmer a moderator has blocked from posting in the comment section.
class FarmerCommentBlock < ApplicationRecord
  belongs_to :farmer_app_login
  validates :farmer_app_login_id, uniqueness: true

  def self.blocked?(login_id)
    exists?(farmer_app_login_id: login_id)
  end
end
