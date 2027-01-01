class FarmerWeatherController < ApplicationController
  def index
    @state = params[:state].to_s.strip
    @district = params[:district].to_s.strip
    @block = params[:block].to_s.strip
    @gram = params[:gram].to_s.strip
    @village = params[:village].to_s.strip
    @locations = ModuleMirror.read_scope("lg-directory-list").map { |r| r.data }.select { |d| @state.blank? || d["state_name"].to_s.casecmp?(@state) }
    @states = ModuleMirror.read_scope("state-master").map { |row| row.data["state_name"].presence }.compact.uniq.sort
    @districts = ModuleMirror.read_scope("district-master").filter_map do |row|
      data = row.data
      data["district_name"].presence if @state.blank? || data["state"].to_s.casecmp?(@state)
    end.uniq.sort
    @locations = @locations.select { |d| @district.blank? || d["district_name"].to_s.casecmp?(@district) }
    @locations = @locations.select { |d| @block.blank? || d["block_name"].to_s.casecmp?(@block) }
    @locations = @locations.select { |d| @gram.blank? || d["gram_name"].to_s.casecmp?(@gram) }
    @locations = @locations.select { |d| @village.blank? || d["village_name"].to_s.downcase.include?(@village.downcase) }
    # Avoid up to 100 external API calls while opening the page.
    @weather_rows = []
    if @district.present?
      begin
        @weather_rows << { state: @state, district: @district, block: @block,
          weather: FarmerWeatherService.for_location(district: @district, state: @state,
            block: @block, gram: @gram, village: @village) }
      rescue StandardError => e
        @error = e.message
      end
    end
  rescue StandardError => e
    @error = e.message
  end
end
