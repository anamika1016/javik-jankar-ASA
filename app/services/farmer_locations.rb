require "net/http"
require "json"

# Uses the same Office List snapshot and vill_all endpoint as Target Mapping.
# Only state is stored as an ASA ID; other entry fields keep their saved names.
class FarmerLocations
  FIELDS = %w[state_id district_name block_name gram_panchayat_name village_name fco_name to_name].freeze
  LABELS = ["State", "District", "Block", "Gram Panchayat", "Village", "FCO", "TO Name"].freeze
  # Farmer 360 feed forms and location summaries stop at the village. FCO/TO
  # remain in the register for other workflows, but are not editable or shown
  # on the farmer content pages.
  FORM_FIELDS = %w[state_id district_name block_name gram_panchayat_name village_name fco_name to_name].freeze
  ZONE_KEYS = { "state_id" => "state", "district_name" => "district", "block_name" => "block",
    "gram_panchayat_name" => "gram_panchayat", "village_name" => "village" }.freeze

  def self.options(values)
    normalized = FIELDS.index_with { |field| (values[field] || values[field.to_sym]).to_s.strip }
    Rails.cache.fetch(["farmer-location-options-v3", normalized], expires_in: 5.minutes) { new(normalized).options }
  end

  def self.state_options
    new({}).state_options
  end

  def initialize(values)
    @values = FIELDS.to_h { |field| [field, (values[field] || values[field.to_sym]).to_s.strip] }
    # Form navigation must use the warm/stale snapshot and never wait for the
    # remote office API. The Office Setup screen is responsible for refreshing
    # that source.
    @offices = OfficeTerritoryDirectory.cached_items
    @by_id = @offices.index_by { |office| office["id"].to_s }
    @zones = @offices.flat_map { |office| Array(office["territory_zones"]) }
  end

  def options
    {
      "state_id" => state_options,
      "district_name" => territory_options("district_name"),
      "block_name" => territory_options("block_name"),
      "gram_panchayat_name" => gram_options,
      "village_name" => village_options,
      "fco_name" => office_options("FCO"),
      "to_name" => office_options("TO")
    }
  end

  def state_options
    pairs(@zones.flat_map { |zone| nodes(zone, "state_id") }, ids: true)
  end

  private

  def label(value)
    value = value["en"].presence || value["hn"] if value.is_a?(Hash)
    value.to_s.strip
  end

  def normalize(value) = label(value).downcase
  def nodes(zone, field) = Array(zone[ZONE_KEYS.fetch(field)]).select { |node| node.is_a?(Hash) }

  def pairs(rows, ids: false)
    rows.filter_map do |node|
      name = label(node["name"])
      next if name.blank?
      [name, ids ? node["id"].to_s : name]
    end.uniq { |name, value| ids ? value : normalize(name) }.sort_by { |name, _| normalize(name) }
  end

  def zone_matches?(zone, fields, allow_missing: false)
    fields.all? do |field|
      selected = @values[field]
      candidates = nodes(zone, field)
      selected.blank? || (allow_missing && candidates.empty?) || candidates.any? do |node|
        candidate = field == "state_id" ? node["id"].to_s : label(node["name"])
        normalize(candidate) == normalize(selected)
      end
    end
  end

  def territory_nodes(field)
    parents = ZONE_KEYS.keys.take(ZONE_KEYS.keys.index(field))
    @zones.select { |zone| zone_matches?(zone, parents) }.flat_map { |zone| nodes(zone, field) }
  end

  def territory_options(field)
    return pairs(district_nodes) if field == "district_name"
    return pairs(block_nodes) if field == "block_name"

    pairs(territory_nodes(field))
  end

  def api_nodes(kind, path, parents)
    AsaLocationNames.index(kind, path, parents).map { |id, name| { "id" => id, "name" => name } }
  end

  def district_nodes
    return territory_nodes("district_name") if @values["state_id"].blank?

    @district_nodes ||= api_nodes(:district, "district_all", { state_id: @values["state_id"] })
  end

  def block_nodes
    return territory_nodes("block_name") if @values["district_name"].blank?

    district = district_nodes.find { |node| normalize(node["name"]) == normalize(@values["district_name"]) }
    return [] unless district

    @block_nodes ||= api_nodes(:block, "block_all", { district_id: district["id"] })
  end

  def gram_nodes
    territory_nodes("gram_panchayat_name")
  end

  def gram_options
    rows = gram_nodes
    if @values["block_name"].present?
      ids = village_rows.map { |row| row["gram_panchayat_id"].to_s }.reject(&:blank?).uniq
      rows = rows.select { |row| ids.include?(row["id"].to_s) } if ids.any?
    end
    pairs(rows)
  end

  def selected_block
    block_nodes.find { |node| normalize(node["name"]) == normalize(@values["block_name"]) }
  end

  def village_rows
    return @village_rows if defined?(@village_rows)
    block = selected_block if @values["block_name"].present?
    return @village_rows = [] unless block

    @village_rows = Rails.cache.fetch(["farmer-entry-vill-all-v1", block["id"].to_s], expires_in: 5.minutes, skip_nil: true) do
      fetch_village_rows(block["id"])
    end || []
  rescue JSON::ParserError, IOError, SystemCallError, Timeout::Error, SocketError => error
    Rails.logger.warn("Farmer entry vill_all lookup failed: #{error.class}")
    @village_rows = []
  end

  def fetch_village_rows(block_id)
    uri = URI("https://asa.ploughmanagro.com/api/vill_all")
    uri.query = URI.encode_www_form(block_id: block_id)
    response = Net::HTTP.start(uri.hostname, uri.port, use_ssl: true, open_timeout: 4, read_timeout: 10) { |http| http.get(uri.request_uri) }
    return nil unless response.is_a?(Net::HTTPSuccess)
    payload = JSON.parse(response.body)
    return nil unless (payload["status"] == true || payload["status_code"] == 200) && payload["result"].is_a?(Array)
    payload["result"].select { |row| row.is_a?(Hash) }
  end

  def village_options
    return territory_options("village_name") if @values["block_name"].blank?

    rows = village_rows
    if @values["gram_panchayat_name"].present?
      ids = gram_nodes.select { |node| normalize(node["name"]) == normalize(@values["gram_panchayat_name"]) }.map { |node| node["id"].to_s }
      rows = rows.select { |row| ids.include?(row["gram_panchayat_id"].to_s) }
    end
    pairs(rows)
  end

  def category(office) = office.dig("office_name", "name").to_s.strip.upcase

  def family(office)
    found = [office]
    loop do
      ids = found.map { |item| item["id"].to_s }
      children = @offices.select { |item| ids.include?(item.dig("parent", "id").to_s) && !ids.include?(item["id"].to_s) }
      break if children.empty?
      found.concat(children)
    end
    found
  end

  def ancestor_fco(office)
    seen = []
    while office && !seen.include?(office["id"].to_s)
      return office if category(office) == "FCO"
      seen << office["id"].to_s
      office = @by_id[office.dig("parent", "id").to_s]
    end
    nil
  end

  def office_options(kind)
    selected_locations = ZONE_KEYS.keys.select { |field| @values[field].present? }
    @offices.select { |office| category(office) == kind }.select do |office|
      if kind == "TO"
        fco = ancestor_fco(office)
        next false unless fco && normalize(fco["name"]) == normalize(@values["fco_name"])
      end
      anchor = %w[block_name district_name state_id village_name gram_panchayat_name].find { |field| @values[field].present? }
      selected_locations.empty? || family(office).any? do |member|
        Array(member["territory_zones"]).any? do |zone|
          nodes(zone, anchor).any? && zone_matches?(zone, selected_locations, allow_missing: true)
        end
      end
    end.map { |office| label(office["name"]) }.reject(&:blank?).uniq.sort_by { |name| normalize(name) }.map { |name| [name, name] }
  end
end
