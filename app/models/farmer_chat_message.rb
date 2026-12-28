class FarmerChatMessage < ApplicationRecord
  MAX_ATTACHMENT_SIZE = 10.megabytes
  IMAGE_TYPES = %w[image/jpeg image/png image/webp image/gif].freeze
  AUDIO_TYPES = %w[audio/mpeg audio/mp4 audio/x-m4a audio/m4a audio/aac audio/ogg audio/wav audio/x-wav audio/webm audio/amr audio/3gpp video/webm video/mp4].freeze

  has_many_attached :attachments
  has_many :push_messages, class_name: "FarmerPushMessage", as: :notifiable, dependent: :destroy
  belongs_to :farmer_chatroom, inverse_of: :messages, touch: true
  has_one :deletion, class_name: "FarmerChatMessageDeletion", dependent: :destroy
  has_one :reply_link, class_name: "FarmerChatMessageReply", dependent: :destroy
  has_many :edits, -> { order(:id) }, class_name: "FarmerChatMessageEdit", dependent: :destroy
  has_one :reply_to, through: :reply_link
  # The id of a message in the same chat this one replies to.
  attr_accessor :reply_to_id
  validate :reply_target_in_same_chat
  after_create :link_reply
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

  DELETED_TEXT = "🚫 Ye message delete kar diya gaya".freeze

  def deleted?
    deletion.present?
  end

  # Deletes the message for everyone, like WhatsApp: the text and files are
  # removed for good, the message stays in the timeline as "deleted", and if
  # it had been made public it leaves the public section too.
  def delete_for_everyone!(by_type:, by_name:)
    return deletion if deleted?

    transaction do
      FarmerComment.kept.where(farmer_chat_message_id: id).find_each { |post| post.soft_delete!(by: by_name.to_s.presence || by_type) }
      create_deletion!(farmer_chatroom_id: farmer_chatroom_id, deleted_by_type: by_type, deleted_by_name: by_name)
      update_columns(body: "", updated_at: Time.current)
      edits.update_all(previous_body: "", updated_at: Time.current)
      farmer_chatroom.with_lock do
        values = {}
        values[:last_message_preview] = DELETED_TEXT if farmer_chatroom.messages.maximum(:id) == id
        if sender_type == "farmer" && farmer_chatroom.pending_messages_count.positive? && farmer_chatroom.messages.where(sender_type: "staff").where("id > ?", id).none?
          values[:pending_messages_count] = farmer_chatroom.pending_messages_count - 1
        end
        farmer_chatroom.update_columns(values) if values.any?
      end
    end
    attachments.each(&:purge_later)
    deletion
  end

  def edited?
    edits.loaded? ? edits.any? : edits.exists?
  end

  def edited_at
    edits.loaded? ? edits.last&.created_at : edits.maximum(:created_at)
  end

  # Edits the text of a message, like WhatsApp: the old text is kept in the
  # edit history, the message is marked edited, and a public copy shows the
  # new text too. Returns false (with errors) when the text cannot be used.
  def edit_body!(new_body, by_type:, by_name:)
    new_body = new_body.to_s.strip
    errors.add(:base, "Delete kiya gaya message edit nahi ho sakta.") if deleted?
    errors.add(:body, "khali nahi ho sakta.") if new_body.blank? && !attachments.attached?
    errors.add(:body, "5000 characters se lamba nahi ho sakta.") if new_body.length > 5000
    raise ActiveRecord::RecordInvalid, self if errors.any?
    return self if new_body == body.to_s

    transaction do
      edits.create!(farmer_chatroom_id: farmer_chatroom_id, previous_body: body.to_s, edited_by_type: by_type, edited_by_name: by_name)
      update_columns(body: new_body, updated_at: Time.current)
      FarmerComment.kept.where(farmer_chat_message_id: id).update_all(body: new_body, updated_at: Time.current)
      farmer_chatroom.update_columns(last_message_preview: new_body.first(180)) if farmer_chatroom.messages.maximum(:id) == id
    end
    edits.reset
    self
  end

  # A short look at a message for a reply's quote.
  def quote_payload
    kind = if deleted? then "deleted"
    elsif attachments.any? { |file| IMAGE_TYPES.include?(file.content_type) } then "image"
    elsif attachments.attached? then "audio"
    else "text"
    end
    preview = deleted? ? DELETED_TEXT : body.to_s.strip.presence || { "image" => "📷 Photo", "audio" => "🎙️ Voice message" }[kind].to_s
    { id: id, sender_type: sender_type, sender_name: sender_name, kind: kind, preview: preview.truncate(120), deleted: deleted? }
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

  def reply_target
    return if reply_to_id.blank?

    @reply_target ||= FarmerChatMessage.find_by(id: reply_to_id, farmer_chatroom_id: farmer_chatroom_id)
  end

  def reply_target_in_same_chat
    errors.add(:reply_to_id, "is not a message in this chat") if reply_to_id.present? && reply_target.nil?
  end

  def link_reply
    create_reply_link!(reply_to: reply_target) if reply_target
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
