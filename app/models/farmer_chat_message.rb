class FarmerChatMessage < ApplicationRecord
  MAX_ATTACHMENT_SIZE = 10.megabytes
  IMAGE_TYPES = %w[image/jpeg image/png image/webp image/gif].freeze
  AUDIO_TYPES = %w[audio/mpeg audio/mp4 audio/x-m4a audio/m4a audio/aac audio/ogg audio/wav audio/x-wav audio/webm audio/amr audio/3gpp video/webm video/mp4].freeze

  has_many_attached :attachments
  has_many :push_messages, class_name: "FarmerPushMessage", as: :notifiable, dependent: :destroy
  belongs_to :farmer_chatroom, inverse_of: :messages, touch: true
  validates :sender_type, inclusion: { in: %w[farmer staff] }
  validates :sender_name, presence: true
  validates :body, presence: true, unless: -> { attachments.attached? }
  validates :body, length: { maximum: 5000 }
  validate :validate_attachments
  after_create :update_inbox
  after_create_commit :notify_farmer, if: -> { sender_type == "staff" }
  attr_accessor :expected_attachment_kind
  validate do
    if %w[image audio voice].include?(expected_attachment_kind) && !attachments.attached?
      errors.add(:attachments, "are required for image/voice messages. Send the actual file using multipart/form-data.")
    end
  end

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

  def notify_farmer
    notification = push_messages.create!(title: "Support replied to your question",
      body: "Open your farmer app conversation to read the reply.")
    FarmerChatReplyPushJob.perform_later(notification.id)
  rescue StandardError => error
    # The answer is already committed; notification configuration must not
    # make the staff member retry and accidentally send the same reply twice.
    notification&.update_columns(status: "Failed", error: "Notification could not be queued.")
    Rails.logger.error("Farmer chat reply notification failed: #{error.class}")
  end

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
    farmer_chatroom.with_lock do
      values = { last_sender_type: sender_type, last_message_preview: preview.first(180), updated_at: Time.current }
      if sender_type == "farmer"
        values[:pending_messages_count] = farmer_chatroom.pending_messages_count + 1
      else
        values[:pending_messages_count] = 0
        values[:unread_replies_count] = farmer_chatroom.unread_replies_count + 1
      end
      values.merge!(source_type: source_type, source_id: source_id, source_title: source_title) if source_type.present?
      values[:subject] = topic if topic.present?
      farmer_chatroom.update_columns(values)
    end
  end
end
