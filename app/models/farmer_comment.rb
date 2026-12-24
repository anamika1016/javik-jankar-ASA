# A comment, question or reply in the farmer app's comment section, as text,
# a voice note or both. Farmers' posts start private: only the author and the
# moderators see them until a moderator makes them public.
class FarmerComment < ApplicationRecord
  VISIBILITIES = %w[private public].freeze
  CONTEXT_TYPES = %w[video news faq].freeze
  MAX_VOICE_SIZE = 10.megabytes
  AUDIO_TYPES = FarmerChatMessage::AUDIO_TYPES

  belongs_to :farmer_app_login, optional: true
  belongs_to :parent, class_name: "FarmerComment", optional: true
  has_many :replies, -> { order(:id) }, class_name: "FarmerComment", foreign_key: :parent_id, inverse_of: :parent
  has_one_attached :voice

  validates :author_type, inclusion: { in: %w[farmer staff] }
  validates :author_name, presence: true
  validates :visibility, inclusion: { in: VISIBILITIES }
  validates :context_type, inclusion: { in: CONTEXT_TYPES }, allow_nil: true
  validates :body, length: { maximum: 5000 }
  validate :body_or_voice
  validate :voice_is_audio
  validate :reply_to_a_top_level_comment

  scope :kept, -> { where(deleted_at: nil) }
  scope :top_level, -> { where(parent_id: nil) }
  scope :visible_to_public, -> { where(visibility: "public") }
  scope :for_context, ->(type, id) { type.present? ? where(context_type: type, context_id: id) : where(context_type: nil) }

  # What a farmer may see: public posts, their own posts, and staff replies in
  # their own conversation.
  scope :visible_to_farmer, lambda { |login_id|
    where(visibility: "public").or(where(farmer_app_login_id: login_id))
      .or(where(author_type: "staff", thread_farmer_app_login_id: login_id))
  }

  # Accept a real multipart upload only, never a URL or base64 text.
  def voice_upload=(file)
    return if file.blank?

    @invalid_voice = !file.is_a?(ActionDispatch::Http::UploadedFile)
    self.voice = file unless @invalid_voice
  end

  def public?
    visibility == "public"
  end

  def status_label
    public? ? "Public" : "Private (pending review)"
  end

  # Makes this post public, with the staff replies under it.
  def publish!(by:)
    transaction do
      update!(visibility: "public", published_at: Time.current, published_by: by)
      replies.kept.where(author_type: "staff", visibility: "private").update_all(visibility: "public", published_at: Time.current, published_by: by, updated_at: Time.current)
    end
  end

  def unpublish!
    update!(visibility: "private", published_at: nil, published_by: nil)
  end

  def soft_delete!(by:)
    update!(deleted_at: Time.current, deleted_by: by)
  end

  private

  def body_or_voice
    errors.add(:base, "Write a comment or record a voice note.") if body.to_s.strip.blank? && !voice.attached?
  end

  def voice_is_audio
    errors.add(:voice, "must be an uploaded audio file") if @invalid_voice
    return unless voice.attached?

    errors.add(:voice, "must be a supported voice/audio file") unless AUDIO_TYPES.include?(voice.content_type)
    errors.add(:voice, "must be 10 MB or smaller") if voice.byte_size > MAX_VOICE_SIZE
    errors.add(:voice, "cannot be empty") if voice.byte_size.zero?
  end

  def reply_to_a_top_level_comment
    errors.add(:parent_id, "must be a comment, not a reply") if parent&.parent_id.present?
  end
end
