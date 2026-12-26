require "digest"

# A farmer who has signed in from the Android app. Identity lives in the ASA
# register; this record is the login trail the web list reads.
class FarmerAppLogin < ApplicationRecord
  has_many :farmer_news_views, class_name: "FarmerNewsView", dependent: :destroy
  IDENTIFIER_TYPES = %w[mobile aadhaar].freeze
  # Indian mobile numbers are ten digits beginning 6, 7, 8 or 9. Checking this
  # before a lookup keeps obvious typos from reaching the register, and keeps
  # an OTP from being aimed at a number that cannot exist.
  INDIAN_MOBILE_FORMAT = /\A[6-9]\d{9}\z/
  INVALID_MOBILE_MESSAGE = "Enter a valid 10-digit mobile number starting with 6, 7, 8 or 9.".freeze

  # Matches index_farmer_app_logins_on_last_logged_in_at exactly. Asking for
  # NULLS LAST instead would make Postgres sort the whole table, and the
  # column is written on every login, so no row has a null here.
  scope :recent_first, -> { order(last_logged_in_at: :desc, id: :desc) }

  has_many :login_events, class_name: "FarmerAppLoginEvent", dependent: :destroy

  # Aadhaar is never stored, so the digest is what links repeat logins by the
  # same card. The register's own farmer id is preferred when it answers with
  # one; the digest only has to carry logins where it does not.
  def self.aadhaar_digest_for(aadhaar_no)
    digits = aadhaar_no.to_s.gsub(/\D/, "")
    return if digits.blank?

    Digest::SHA256.hexdigest("farmer-app-login:#{digits}")
  end

  def self.normalize_mobile(mobile)
    digits = mobile.to_s.gsub(/\D/, "")
    digits.length >= 10 ? digits[-10, 10] : digits
  end

  # "+91 78980-71513" and "07898071513" are accepted -- it is the ten-digit
  # number inside them that has to be valid. Only the country code and a
  # trunk zero may precede it; anything else in front means the whole thing
  # was mistyped, so taking the last ten digits of it would be a guess.
  def self.valid_mobile?(mobile)
    digits = mobile.to_s.gsub(/\D/, "")
    digits = digits.delete_prefix("00") if digits.length == 14 && digits.start_with?("00")
    digits = digits.delete_prefix("91") if digits.length == 12 && digits.start_with?("91")
    digits = digits.delete_prefix("0") if digits.length == 11 && digits.start_with?("0")

    digits.match?(INDIAN_MOBILE_FORMAT)
  end

  # Called once a farmer has passed OTP. `farmer` is the register payload.
  def self.record_login!(farmer:, identifier_type:, aadhaar_no: nil, ip: nil, device: nil,
                         app_version: nil, latitude: nil, longitude: nil, place: nil)
    farmer = farmer.to_h.with_indifferent_access
    external_id = farmer[:id].presence&.to_s
    digest = aadhaar_digest_for(aadhaar_no.presence || farmer[:aadhaar_no])
    aadhaar_digits = aadhaar_no.presence.to_s.gsub(/\D/, "")
    aadhaar_digits = farmer[:aadhaar_no].to_s.gsub(/\D/, "") if aadhaar_digits.blank?

    # The register's own id identifies the farmer. The Aadhaar digest is only
    # a fallback for when the register answers without one -- using it as well
    # would let a different farmer id that happens to carry the same Aadhaar
    # take over an existing farmer's row.
    record = find_by(farmer_external_id: external_id) if external_id.present?
    record ||= find_by(aadhaar_digest: digest) if external_id.blank? && digest.present?
    record ||= new

    now = Time.current
    afl = afl_enrichment(farmer)
    # The register sends only numeric ids for the place, so they are resolved
    # against its own masters; AFL is the fallback when it sends nothing.
    places = AsaLocationNames.for_land_row(primary_land_row(farmer))
    record.assign_attributes(
      farmer_external_id: external_id.presence || record.farmer_external_id,
      full_name: farmer[:full_name].presence || farmer[:farmer_name].presence || record.full_name,
      mobile_no: normalize_mobile(farmer[:mobile_no]).presence || record.mobile_no,
      aadhaar_last4: aadhaar_digits.presence&.last(4) || record.aadhaar_last4,
      aadhaar_digest: digest.presence || record.aadhaar_digest,
      last_identifier_type: identifier_type.to_s.presence_in(IDENTIFIER_TYPES) || record.last_identifier_type,
      father_husband_name: farmer[:father_husband_name].presence || record.father_husband_name,
      village_name: register_place(farmer, :village) || places[:village_name] ||
        afl[:village_name] || record.village_name,
      gram_panchayat_name: farmer[:gram_panchayat_name].presence || farmer[:gram_name].presence || primary_land_row(farmer)[:gram_panchayat_name].presence || primary_land_row(farmer)[:gram_name].presence || record.gram_panchayat_name,
      block_name: register_place(farmer, :block) || places[:block_name] || record.block_name,
      district_name: register_place(farmer, :district) || places[:district_name] || record.district_name,
      state_name: register_place(farmer, :state) || places[:state_name] || record.state_name,
      # Which state's news and videos this farmer sees. Kept as the id so the
      # feed match cannot be thrown off by how a name is spelt.
      state_id: primary_land_row(farmer)[:state_id].presence&.to_s || record.state_id,
      fco_name: farmer[:fco_name].presence || farmer[:fco_team_name].presence ||
        afl[:fco_name] || record.fco_name,
      to_name: farmer[:to_name].presence || farmer[:to_office_name].presence || record.to_name,
      ics_name: farmer[:ics_team_name].presence || farmer[:ics_name].presence ||
        afl[:ics_name] || record.ics_name,
      tracenet_id: farmer[:tracenet_id].presence || afl[:tracenet_id] || record.tracenet_id,
      login_count: record.login_count.to_i + 1,
      first_logged_in_at: record.first_logged_in_at || now,
      last_logged_in_at: now,
      last_login_ip: ip.presence || record.last_login_ip,
      last_device: device.to_s.first(200).presence || record.last_device,
      last_app_version: app_version.to_s.first(40).presence || record.last_app_version,
      last_login_latitude: latitude || record.last_login_latitude,
      last_login_longitude: longitude || record.last_login_longitude,
      last_login_place: place.to_s.first(200).presence || record.last_login_place
    )
    record.save!
    # The summary row above is overwritten on every login, so the sign-in is
    # also kept as its own row -- that is what the date filter reads.
    record.login_events.create!(
      logged_in_at: now,
      identifier_type: record.last_identifier_type,
      ip: ip.presence,
      device: device.to_s.first(200).presence,
      app_version: app_version.to_s.first(40).presence,
      latitude: latitude,
      longitude: longitude,
      place: place.to_s.first(200).presence
    )
    record
  end

  # The register spells places differently depending on which block of the
  # payload they come from, so try the shapes it is known to use. Its land
  # rows normally carry village_id but no village_name, which is why the
  # caller falls back to the AFL master.
  # The register sends land either as land_details or, for many farmers,
  # nested as family_details.land_details. Reading only the first left those
  # farmers without a state, so they received only All States posts.
  def self.land_rows(farmer)
    farmer = farmer.to_h.with_indifferent_access
    family = farmer[:family_details].is_a?(Hash) ? farmer[:family_details] : {}
    (Array(farmer[:land_details]) + Array(family[:land_details])).select { |row| row.is_a?(Hash) }
  end

  def self.register_place(farmer, kind)
    farmer["#{kind}_name"].presence ||
      farmer.dig(:address, kind).presence ||
      farmer.dig(:grouping, kind).presence ||
      land_rows(farmer).filter_map { |row| row.is_a?(Hash) ? row["#{kind}_name"].presence : nil }.first
  end
  private_class_method :register_place

  # A farmer can hold several plots. They sit in one village in practice, so
  # the first row that actually carries a village is the one to read.
  def self.primary_land_row(farmer)
    rows = land_rows(farmer).select { |row| row.is_a?(Hash) }
    primary = rows.find { |row| row["village_id"].present? } || rows.first || {}
    # Some register responses put the state on the farmer rather than the
    # land row. Preserve those parent fields when the land row omits them.
    farmer.slice(:state_id, :district_id, :block_id, :village_id)
      .merge(primary.compact_blank).with_indifferent_access
  end
  private_class_method :primary_land_row

  # Village, FCO and ICS names the register only identifies by id. AFL already
  # holds the name for the same village_id, so the list can show a place
  # instead of a number without another call to the register.
  def self.afl_enrichment(farmer)
    return {} unless "Afl".safe_constantize&.table_exists?

    village_id = land_rows(farmer).filter_map do |row|
      row["village_id"].presence if row.is_a?(Hash)
    end.first.presence || farmer[:village_id].presence
    candidates = mobile_candidates(farmer[:mobile_no])
    return {} if candidates.blank? && village_id.blank?

    # Written against the mobile_no and village_id indexes on purpose. Matching
    # with regexp_replace instead would read every AFL row on each login.
    scope = Afl.select(:id, :mobile_no, :village_id, :village_name, :fco, :ics_name, :tracenet_no)
    relation =
      if candidates.present? && village_id.present?
        scope.where(mobile_no: candidates).or(scope.where(village_id: village_id.to_s))
      elsif candidates.present?
        scope.where(mobile_no: candidates)
      else
        scope.where(village_id: village_id.to_s)
      end

    # One trip covers both lookups. A row matched on mobile is this farmer, so
    # its FCO, ICS and Tracenet belong to them; a row matched only on village
    # belongs to some other farmer, so nothing but the village name is taken.
    rows = relation.limit(25).to_a
    own_row = rows.find { |row| candidates.include?(row.mobile_no.to_s) }
    village_row = own_row || rows.first
    return {} if village_row.blank?

    details = { village_name: village_row.village_name.presence }
    if own_row
      details.merge!(
        fco_name: own_row.fco.presence,
        ics_name: own_row.ics_name.presence,
        tracenet_id: own_row.tracenet_no.presence
      )
    end
    details.compact
  rescue StandardError => error
    Rails.logger.warn("FarmerAppLogin AFL enrichment failed: #{error.class} - #{error.message}")
    {}
  end
  private_class_method :afl_enrichment

  # AFL stores the number however it was imported. Listing the known spellings
  # keeps the lookup an indexed equality instead of a scan.
  def self.mobile_candidates(mobile)
    last10 = normalize_mobile(mobile)
    return [] unless last10.length == 10

    [last10, "91#{last10}", "+91#{last10}", "0#{last10}"]
  end
  private_class_method :mobile_candidates

  # When the list is filtered to one date, the query attaches that day's own
  # figures as extra columns. Everything the list and the export print goes
  # through these, so one set of templates serves both modes.
  def display_login_count
    day_value(:day_login_count)&.to_i || login_count
  end

  def display_first_login
    as_time(day_value(:day_first_login)) || first_logged_in_at
  end

  def display_last_login
    as_time(day_value(:day_last_login)) || last_logged_in_at
  end

  def display_identifier_type
    day_value(:day_identifier_type).presence || last_identifier_type
  end

  def display_ip = day_value(:day_ip).presence || last_login_ip
  def display_device = day_value(:day_device).presence || last_device
  def display_app_version = day_value(:day_app_version).presence || last_app_version
  def display_place = day_value(:day_place).presence || last_login_place
  def display_latitude = day_value(:day_latitude) || last_login_latitude
  def display_longitude = day_value(:day_longitude) || last_login_longitude

  # True when this row came from the date-filtered query, so the view can say
  # "logins on this date" rather than "logins in total".
  def day_scoped?
    has_attribute?(:day_login_count)
  end

  # okhttp, Dalvik, curl and friends are the HTTP library the app is built
  # on, not the handset. When the app sends no device name the server falls
  # back to the user agent, and showing that under "Device" reads like a bug.
  HTTP_CLIENT_AGENT = /\A(?:okhttp|dalvik|mozilla|curl|wget|python-requests|java\/|
                          apache-httpclient|ktor|retrofit|postman|insomnia|axios)/ix

  # The handset the app reported, or nil when it reported none.
  def reported_device
    value = display_device.to_s.strip
    value.presence unless value.blank? || value.match?(HTTP_CLIENT_AGENT)
  end

  # The HTTP client string, shown separately and labelled for what it is.
  def client_agent
    value = display_device.to_s.strip
    value.presence if value.match?(HTTP_CLIENT_AGENT)
  end

  def masked_mobile
    digits = mobile_no.to_s.gsub(/\D/, "")
    return "-" if digits.blank?

    "#{'*' * [digits.length - 4, 0].max}#{digits.last(4)}"
  end

  def masked_aadhaar
    aadhaar_last4.present? ? "XXXX-XXXX-#{aadhaar_last4}" : "-"
  end

  private

  # Only present on rows loaded by the date-filtered query.
  def day_value(name)
    has_attribute?(name) ? self[name] : nil
  end

  # A column built in SQL can come back as a string depending on the adapter.
  def as_time(value)
    return if value.blank?

    value.respond_to?(:in_time_zone) ? value.in_time_zone : Time.zone.parse(value.to_s)
  end
end
