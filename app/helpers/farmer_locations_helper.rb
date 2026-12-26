module FarmerLocationsHelper
  def farmer_location_text(login)
    return "Location unavailable" unless login

    ([login.state_name] + FarmerLocations::FIELDS.drop(1).map { |field| login.public_send(field) })
      .compact_blank.join(" / ").presence || "Location unavailable"
  end
end
