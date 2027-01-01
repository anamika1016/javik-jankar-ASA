# Shared behaviour for anything published to the farmer app: news and videos.
#
# A row with blank location levels goes to every farmer at those levels; filled
# levels are matched against the farmer profile. State matching is by ID,
# while the lower levels use the names saved by the web form.
module FarmerBroadcast
  extend ActiveSupport::Concern

  ALL_STATES = "All States".freeze
  STATUSES = %w[Active Inactive].freeze
  LOCATION_FIELDS = %w[district_name block_name gram_panchayat_name village_name fco_name to_name].freeze

  included do
    validates :title, presence: true
    validates :status, inclusion: { in: STATUSES }

    scope :active, -> { where(status: "Active") }
    scope :newest_first, -> { order(published_at: :desc, id: :desc) }

    # Matches index_..._on_feed: status, then state, then published_at.
    scope :for_state, lambda { |state_id|
      state = state_id.to_s.strip
      state.present? ? where(state_id: [nil, state]) : where(state_id: nil)
    }

    # A blank level means All at that level. A targeted entry therefore
    # reaches a farmer only when every saved level matches the farmer profile.
    # State remains ID-based; the lower levels are the names saved by the form.
    scope :for_location, lambda { |login|
      state = login&.state_id.to_s.strip
      # Blank state_id is global only when state_name is also blank or
      # explicitly All States. A legacy row labelled Odisha must not leak to
      # an MP farmer just because its state_id was lost.
      global_state = arel_table[:state_id].eq(nil).and(
        arel_table[:state_name].eq(nil).or(arel_table[:state_name].eq("")).or(arel_table[:state_name].eq(ALL_STATES))
      )
      scope = state.present? ? where(arel_table[:state_id].eq(state).or(global_state)) : where(global_state)
      LOCATION_FIELDS.each do |field|
        value = login&.public_send(field).to_s.strip
        scope = scope.where(field => value.present? ? [nil, value] : nil)
      end
      scope
    }

    before_validation :normalise_state
    before_validation { self.published_at ||= Time.current }
    before_validation { self.status = "Active" if status.blank? }
  end

  # "youtu.be/abc" typed without a scheme is a URL a person means. A browser
  # url_field silently refuses to submit it, so the field is a plain text box
  # and the scheme is added here instead of the link being lost.
  def self.normalise_url(value)
    text = value.to_s.strip
    return if text.blank?
    return text if text.match?(%r{\Ahttps?://}i)

    "https://#{text.delete_prefix('//')}"
  end

  def all_states?
    state_id.blank?
  end

  def state_label
    all_states? ? ALL_STATES : state_name.presence || "State ##{state_id}"
  end

  def active?
    status == "Active"
  end

  private

  # A blank state means every state. The name is stored alongside the id so
  # the list does not have to call the master API to render a row.
  def normalise_state
    self.state_id = state_id.to_s.strip.presence
    self.state_name = if state_id.present?
      # Never retain the previous state's label when an edit changes only the
      # ID. The label is display data and must follow the selected master ID.
      AsaLocationNames.state(state_id).presence || state_name.presence
    end
  end
end
