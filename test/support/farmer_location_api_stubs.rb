module FarmerLocationApiStubs
  def stub_entry_location_apis(offices:, villages: {})
    @original_entry_index = AsaLocationNames.method(:index)
    @original_entry_offices = OfficeTerritoryDirectory.method(:items)
    @original_entry_villages = FarmerLocations.instance_method(:fetch_village_rows)
    AsaLocationNames.define_singleton_method(:index) do |kind, _path, parents|
      parent_key = parents.key?(:state_id) ? "state" : "district"
      wanted = parents.values.first.to_s
      key = kind == :district ? "district" : "block"
      offices.flat_map { |office| Array(office["territory_zones"]) }
        .select { |zone| Array(zone[parent_key]).any? { |node| node["id"].to_s == wanted } }
        .flat_map { |zone| Array(zone[key]) }.to_h do |node|
          name = node["name"].is_a?(Hash) ? node["name"]["en"] : node["name"]
          [node["id"].to_s, name]
        end
    end
    OfficeTerritoryDirectory.define_singleton_method(:items) { offices }
    FarmerLocations.define_method(:fetch_village_rows) { |block_id| villages.fetch(block_id.to_s, []) }
  end

  def restore_entry_location_apis
    AsaLocationNames.define_singleton_method(:index, @original_entry_index) if @original_entry_index
    OfficeTerritoryDirectory.define_singleton_method(:items, @original_entry_offices) if @original_entry_offices
    FarmerLocations.define_method(:fetch_village_rows, @original_entry_villages) if @original_entry_villages
    FarmerLocations.send(:private, :fetch_village_rows)
  end

  def location_zone(state_id: "1", state: "Madhya Pradesh", district: "Dhar", block_id: "b1", block: "Manawar", grams: [], villages: [])
    node = ->(id, name) { { "id" => id, "name" => { "en" => name } } }
    { "state" => [node.call(state_id, state)], "district" => [node.call("d#{state_id}", district)],
      "block" => [node.call(block_id, block)], "gram_panchayat" => grams.map { |id, name| node.call(id, name) },
      "village" => villages.map { |id, name| node.call(id, name) } }
  end

  def location_office(id, name, type, parent_id: nil, zones: [])
    { "id" => id, "name" => name, "office_name" => { "name" => type },
      "parent" => parent_id && { "id" => parent_id }, "territory_zones" => zones }
  end
end
