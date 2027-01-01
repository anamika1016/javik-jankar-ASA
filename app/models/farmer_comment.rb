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
  has_many_attached :photos
  belongs_to :farmer_chat_message, optional: true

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
  # No context = every public post; a video/news/FAQ = only its posts.
  scope :for_context, ->(type, id) { type.present? ? where(context_type: type, context_id: id) : all }

  # What a farmer may see: only moderator-approved public posts and staff
  # replies that belong to their own thread. A pending farmer comment remains
  # private to moderators until it is explicitly published.
  scope :visible_to_farmer, lambda { |login_id|
    where(visibility: "public")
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

  # Makes a farmer chat message public. A farmer's message becomes a post; a
  # staff message becomes a reply under the latest public farmer message
  # before it in the same chat. Returns the post, or raises with a reason.
  def self.publish_chat_message!(message, by:)
    raise ArgumentError, "Delete kiya gaya message public nahi ho sakta." if message.deleted?

    existing = find_by(farmer_chat_message_id: message.id)
    if existing
      existing.update!(visibility: "public", published_at: Time.current, published_by: by, deleted_at: nil, deleted_by: nil)
      return existing
    end

    room = message.farmer_chatroom
    parent = nil
    if message.sender_type == "staff"
      parent = kept.top_level.where(visibility: "public", farmer_chat_message_id: room.messages.where("id < ?", message.id).select(:id))
        .order(farmer_chat_message_id: :desc).first
      raise ArgumentError, "Pehle farmer ka sawaal public karein, phir uska jawab." unless parent
    end

    comment = new(
      farmer_chat_message: message, parent: parent,
      farmer_app_login_id: message.sender_type == "farmer" ? room.farmer_app_login_id : nil,
      thread_farmer_app_login_id: room.farmer_app_login_id,
      author_type: message.sender_type, author_name: message.sender_name,
      context_type: parent ? parent.context_type : message.source_type.presence_in(CONTEXT_TYPES),
      context_id: parent ? parent.context_id : (message.source_id if message.source_type.presence_in(CONTEXT_TYPES)),
      context_title: parent ? parent.context_title : (message.source_title.presence || message.topic.presence || room.subject),
      body: message.body.to_s, visibility: "public", published_at: Time.current, published_by: by
    )
    message.attachments.each do |file|
      if FarmerChatMessage::IMAGE_TYPES.include?(file.content_type)
        comment.photos.attach(file.blob)
      elsif !comment.voice.attached?
        comment.voice.attach(file.blob)
      end
    end
    comment.save!
    comment
  end

  def unpublish!
    update!(visibility: "private", published_at: nil, published_by: nil)
  end

  def soft_delete!(by:)
    update!(deleted_at: Time.current, deleted_by: by)
  end

  private

  def body_or_voice
    errors.add(:base, "Write a comment or record a voice note.") if body.to_s.strip.blank? && !voice.attached? && !photos.attached?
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
