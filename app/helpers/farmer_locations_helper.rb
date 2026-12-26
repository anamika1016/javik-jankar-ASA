module FarmerLocationsHelper
  def farmer_location_text(login, include_office: true)
    return "Location unavailable" unless login

    fields = include_office ? FarmerLocations::FIELDS.drop(1) : FarmerLocations::FORM_FIELDS.drop(1)
    ([login.state_name] + fields.map { |field| login.public_send(field) })
      .compact_blank.join(" / ").presence || "Location unavailable"
  end
end
