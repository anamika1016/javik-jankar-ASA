# Request-local office aliases for dashboard farmer and target reports.
class DashboardFcoDirectory
  class Store < ActiveSupport::CurrentAttributes
    attribute :offices, :office_lookup, :office_matches
  end

  def self.bare_name(value)
    AgreementVrpScope.office_key(value).titleize
  end

  def self.offices
    Store.offices ||= begin
      # Some target mappings use office-master IDs or name IDs, while AFL uses
      # another ID. Keep every saved alias so a populated target office does not
      # disappear from farmer reports or JJ summary boxes.
      farmer_pairs = Afl.distinct.pluck(:fco_id, :fco)
      farmer_ids = farmer_pairs.map { |id, _name| id.to_s.strip }.to_set
      pairs = farmer_pairs + TargetMapping.distinct.pluck(:fco_id, :fco_name)
      pairs.group_by { |id, _name| id.to_s.strip }.filter_map do |id, rows|
        next if invalid?(id)
        names = rows.map { |_id, name| name.to_s.strip }.reject { |name| invalid?(name) }.uniq.sort
        label = names.first || id
        { id: id, name: bare_name(label), raw_name: label, aliases: names, farmer_master: farmer_ids.include?(id) }
      end.sort_by { |office| [office[:name], office[:farmer_master] ? 0 : 1, office[:id]] }
    end
  end

  # Values that mean "nothing recorded" rather than an identity of their own.
  # Exposed because the summary counts apply the same rule in SQL, and the box
  # and its View List have to agree on what counts as an identity.
  PLACEHOLDER_VALUES = %w[null nil none n/a -].freeze

  def self.invalid?(value)
    value.blank? || PLACEHOLDER_VALUES.include?(value.to_s.downcase)
  end

  def self.names
    offices.map { |office| office[:name] }.uniq
  end

  def self.ids
    offices.map { |office| office[:id] }
  end

  def self.name_by_id
    offices.to_h { |office| [office[:id], office[:name]] }
  end

  def self.id_by_name
    offices.to_h { |office| [office[:name].downcase, office[:id]] }
  end

  def self.offices_for(value)
    key = AgreementVrpScope.office_key(value)
    return [] if key.blank?
    source = offices
    lookup = Store.office_lookup
    unless lookup && lookup[:source].equal?(source)
      ids = Hash.new { |hash, name| hash[name] = [] }
      names = Hash.new { |hash, name| hash[name] = [] }
      source.each_with_index do |office, position|
        ids[office[:id]] << position
        [office[:name], *office[:aliases]].map { |name| AgreementVrpScope.office_key(name) }.uniq.each do |name|
          names[name] << position
        end
      end
      lookup = Store.office_lookup = { source: source, ids: ids, names: names }
    end
    # A dashboard resolves the same FCO alias for every target/farmer row.
    # The directory is request-local, so memoizing the pure lookup cannot make
    # a different office visible; return a new Array as before for callers
    # which treat the result as mutable.
    matches = Store.office_matches
    unless matches && matches[:source].equal?(source)
      matches = Store.office_matches = { source: source, values: {} }
    end
    cached = matches[:values][[value.to_s.strip, key]]
    return cached.dup if cached

    positions = lookup[:ids].fetch(value.to_s.strip, []) + lookup[:names].fetch(key, [])
    result = positions.uniq.sort.map { |position| source[position] }.freeze
    matches[:values][[value.to_s.strip, key]] = result
    result.dup
  end

  def self.office_for(value)
    offices_for(value).first
  end

  def self.ids_for(value)
    offices_for(value).map { |office| office[:id] }.uniq
  end

  def self.id_for(value)
    office_for(value)&.dig(:id)
  end

  def self.name_for(value)
    office_for(value)&.dig(:name) || value.to_s
  end

  def self.aliases_for(value)
    offices_for(value).flat_map do |office|
      [office[:id], office[:name], office[:raw_name], *office[:aliases], "FCO-C #{office[:name]}", "FCO-#{office[:name]}"]
    end.uniq
  end

  def self.filter_values
    offices.flat_map { |office| aliases_for(office[:id]) }
  end
end
