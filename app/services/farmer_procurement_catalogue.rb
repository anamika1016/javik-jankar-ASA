# App form choices and the server-owned snapshot saved with a submission.
# Parent names/IDs always come from the active web masters.
class FarmerProcurementCatalogue
  class InvalidSelection < StandardError; end

  def initialize(kind:, input:, base_url:)
    @kind, @input, @base_url = kind, input, base_url
  end

  def options
    selection
    @options
  end

  def snapshot
    selection
    @snapshot
  end

  def self.units
    CropCatalogue.active_records("unit-master").filter_map do |row|
      name = row.data["unit_name"].to_s.strip
      { id: row.id, name: name } if name.present?
    end.uniq { |row| row[:name].squish.downcase }.sort_by { |row| row[:name].squish.downcase }
  end

  private

  def selection
    return if @options

    @kind == "crop_sale" ? crop_selection : seed_selection
  end

  def find(rows, field)
    return if @input[field].blank?

    rows.find { |row| row[:id].to_s == @input[field].to_s.strip } || invalid!
  end

  def invalid!
    raise InvalidSelection, "Selected crop, seed product or parent selection is unavailable or does not match."
  end

  def ensure_match(parent, name)
    invalid! if parent && !same_name?(parent[:name], name)
  end

  def same_name?(left, right)
    left.to_s.squish.casecmp?(right.to_s.squish)
  end

  def crop_selection
    invalid! if %i[seed_crop_id seed_variety_id seed_product_id].any? { |key| @input[key].present? }
    catalogue = CropCatalogue.new
    season = find(catalogue.seasons, :crop_season_id)
    type = find(catalogue.types(crop_season: season&.dig(:name)), :crop_type_id)
    crop = find(catalogue.crops, :crop_id)
    if crop
      ensure_match(season, crop[:crop_season])
      ensure_match(type, crop[:crop_type])
      invalid! if type && !same_name?(type[:crop_season], crop[:crop_season])
      season ||= catalogue.seasons.find { |row| same_name?(row[:name], crop[:crop_season]) }
      type ||= catalogue.types(crop_season: season[:name]).find { |row| same_name?(row[:name], crop[:crop_type]) }
    elsif type
      season ||= catalogue.seasons.find { |row| same_name?(row[:name], type[:crop_season]) }
    end
    selected = { crop_season_id: season&.dig(:id), crop_type_id: type&.dig(:id), crop_id: crop&.dig(:id) }
    @options = { crop_seasons: catalogue.seasons,
      crop_types: season ? catalogue.types(crop_season: season[:name]) : [],
      crops: type ? catalogue.crops(crop_season: season[:name], crop_type: type[:name]) : [], selected: selected }
    @snapshot = crop ? crop.merge(selected).as_json : {}
  end

  def seed_selection
    invalid! if %i[crop_season_id crop_type_id crop_id].any? { |key| @input[key].present? }
    catalogue = SeedCatalogue.new(base_url: @base_url)
    crop = find(catalogue.crops, :seed_crop_id)
    variety = find(catalogue.varieties(seed_crop: crop&.dig(:name)), :seed_variety_id)
    product = find(catalogue.products, :seed_product_id)
    if product
      ensure_match(crop, product[:seed_crop])
      ensure_match(variety, product[:seed_variety])
      invalid! if variety && !same_name?(variety[:seed_crop], product[:seed_crop])
      crop ||= catalogue.crops.find { |row| same_name?(row[:name], product[:seed_crop]) }
      variety ||= catalogue.varieties(seed_crop: crop[:name]).find { |row| same_name?(row[:name], product[:seed_variety]) }
    elsif variety
      crop ||= catalogue.crops.find { |row| same_name?(row[:name], variety[:seed_crop]) }
    end
    selected = { seed_crop_id: crop&.dig(:id), seed_variety_id: variety&.dig(:id), seed_product_id: product&.dig(:id) }
    @options = { seed_crops: catalogue.crops,
      seed_varieties: crop ? catalogue.varieties(seed_crop: crop[:name]) : [],
      seed_products: variety ? catalogue.products(seed_crop: crop[:name], seed_variety: variety[:name], fpo: @input[:fpo]) : [], selected: selected }
    @snapshot = product ? product.merge(selected).as_json : {}
  end
end
