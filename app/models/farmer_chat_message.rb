class FarmerChatMessage < ApplicationRecord
  MAX_ATTACHMENT_SIZE = 10.megabytes
  IMAGE_TYPES = %w[image/jpeg image/png image/webp image/gif].freeze
  AUDIO_TYPES = %w[audio/mpeg audio/mp4 audio/aac audio/ogg audio/wav audio/x-wav audio/webm audio/amr audio/3gpp video/webm].freeze

  has_many_attached :attachments
  belongs_to :farmer_chatroom, inverse_of: :messages, touch: true
  validates :sender_type, inclusion: { in: %w[farmer staff] }
  validates :sender_name, presence: true
  validates :body, presence: true, unless: -> { attachments.attached? }
  validates :body, length: { maximum: 5000 }
  validate :validate_attachments
  after_create :update_inbox

  # Accept actual multipart uploads only, never client-supplied blob ids or URLs.
  def uploads=(files)
    files = Array(files).reject(&:blank?)
    @invalid_upload = files.any? { |file| !file.is_a?(ActionDispatch::Http::UploadedFile) }
    self.attachments = files unless @invalid_upload
  end

  def attachment_kind(attachment)
    IMAGE_TYPES.include?(attachment.content_type) ? "image" : "audio"
  end

  private

  def validate_attachments
    errors.add(:attachments, "must be uploaded files") if @invalid_upload
    errors.add(:attachments, "cannot exceed 5 files per message") if attachments.size > 5
    attachments.each do |attachment|
      errors.add(:attachments, "must be a JPG, PNG, WebP, GIF image or a supported voice/audio file") unless (IMAGE_TYPES + AUDIO_TYPES).include?(attachment.content_type)
      errors.add(:attachments, "must be 10 MB or smaller per file") if attachment.byte_size > MAX_ATTACHMENT_SIZE
      errors.add(:attachments, "cannot be empty") if attachment.byte_size.zero?
    end
  end

  def update_inbox
    preview = body.to_s.presence || (attachments.any? { |file| IMAGE_TYPES.include?(file.content_type) } ? "Photo message" : "Voice message")
    farmer_chatroom.update_columns(last_sender_type: sender_type, last_message_preview: preview.first(180))
  end
end
