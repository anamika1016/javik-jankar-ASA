# Farmer 360: look a farmer up in the ASA register by mobile or Aadhaar and show
# whatever that record holds. Read-only -- nothing here writes to our database.
class Farmer360Controller < ApplicationController
  def index
    @mobile_no = params[:mobile_no].to_s.strip
    @aadhaar_no = params[:aadhaar_no].to_s.strip
    return if @mobile_no.blank? && @aadhaar_no.blank?

    if @mobile_no.present? && !FarmerAppLogin.valid_mobile?(@mobile_no)
      @error = FarmerAppLogin::INVALID_MOBILE_MESSAGE
      return
    end

    lookup = if @mobile_no.present?
      FarmerRegisterLookup.by_mobile(@mobile_no)
    else
      FarmerRegisterLookup.by_aadhaar(@aadhaar_no)
    end

    @result = lookup.farmer
    @error = lookup.error
  end

  def export
    mobile_no = params[:mobile_no].to_s.strip
    aadhaar_no = params[:aadhaar_no].to_s.strip
    lookup = mobile_no.present? ? FarmerRegisterLookup.by_mobile(mobile_no) : FarmerRegisterLookup.by_aadhaar(aadhaar_no)
    return redirect_to farmer360_path(mobile_no: mobile_no, aadhaar_no: aadhaar_no), alert: (lookup.error || "Farmer not found.") unless lookup.found?

    rows = export_rows(lookup.farmer)
    send_xlsx(headers: ["Section", "Field", "Value"], rows: rows,
      filename: "farmer-360-#{Date.current.iso8601}.xlsx", sheet_name: "Farmer 360")
  end

  private

  def export_rows(result)
    result.flat_map do |section, value|
      if value.is_a?(Array)
        value.flat_map.with_index(1) do |record, index|
          record.is_a?(Hash) ? record.map { |field, field_value| ["#{section} ##{index}", field, export_value(field_value)] } : [[section.to_s, "Value", export_value(record)]]
        end
      elsif value.is_a?(Hash)
        value.map { |field, field_value| [section.to_s, field, export_value(field_value)] }
      else
        [["Farmer", section, export_value(value)]]
      end
    end
  end

  def export_value(value)
    value.is_a?(Array) || value.is_a?(Hash) ? value.to_json : value
  end
end
