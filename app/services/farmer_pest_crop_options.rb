class FarmerPestCropOptions
  def self.all
    Rails.cache.fetch("farmer-pest-crop-options-v1", expires_in: 5.minutes) { build }
  end

  def self.build
    catalogue = CropCatalogue.new
    seasons = catalogue.seasons
    types = seasons.flat_map { |season| catalogue.types(crop_season: season[:name]) }
    crops = types.flat_map { |type| catalogue.crops(crop_season: type[:crop_season], crop_type: type[:name]) }

    # Include crops entered through Sell Crop Requests, while keeping the
    # master catalogue as the primary source.
    FarmerProcurementRequest.where(request_kind: "crop_sale").find_each do |request|
      details = request.catalogue_details || {}
      name = details["name"].presence || details["crop_name"].presence
      crops << { id: "sell-#{request.id}", name: name, grade: nil,
        crop_season: details["crop_season"], crop_type: details["crop_type"] } if name.present?
    end

    { crop_seasons: unique(seasons), crop_types: unique(types), crops: unique(crops) }
  end

  def self.unique(rows)
    rows.compact.uniq { |row| [row[:name].to_s.squish.downcase, row[:crop_season].to_s.squish.downcase, row[:crop_type].to_s.squish.downcase] }
  end
  private_class_method :unique
end
