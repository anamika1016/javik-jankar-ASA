# Month-wise last dates saved from a deadline page (Financial Year + Month ->
# Last Date), kept as one JSON app setting: { "2026-12" => "2027-01-15" }.
# Used by Target Mapping Deadline and Bill Process Deadline.
class MonthDeadlineList
  MONTHS = Date::MONTHNAMES.compact.map(&:downcase).freeze

  attr_reader :setting_key

  def initialize(setting_key)
    @setting_key = setting_key
  end

  # Saved months, newest first; bad entries are skipped.
  def dates
    raw = JSON.parse(AppSetting.value_for(setting_key).presence || "{}")
    return {} unless raw.is_a?(Hash)

    raw.select { |key, value| key.to_s.match?(/\A\d{4}-\d{2}\z/) && (Date.iso8601(value.to_s) rescue false) }
      .sort.reverse.to_h
  rescue StandardError => e
    Rails.logger.warn("Month deadlines read failed (#{setting_key}): #{e.class}: #{e.message}")
    {}
  end

  def store!(month_key, date, updated_by: nil)
    AppSetting.store!(setting_key, dates.merge(month_key => date.iso8601).to_json, updated_by: updated_by)
  end

  def remove!(month_key, updated_by: nil)
    AppSetting.store!(setting_key, dates.except(month_key).to_json, updated_by: updated_by)
  end

  # "2026-2027" + "January" -> "2027-01" (the financial year starts in April).
  def self.month_key(financial_year, month_name)
    start_year = financial_year.to_s[/\b\d{4}\b/]&.to_i
    month = MONTHS.index(month_name.to_s.strip.downcase)
    return if start_year.nil? || month.nil?

    month += 1
    format("%04d-%02d", start_year + (month < 4 ? 1 : 0), month)
  end

  def self.label(month_key)
    year, month = month_key.to_s.split("-").map(&:to_i)
    "#{Date::MONTHNAMES[month]} #{year}"
  end

  # Previous, current and next financial year, like "2026-2027".
  def self.financial_year_options(today = Date.current)
    start = today.month >= 4 ? today.year : today.year - 1
    [start - 1, start, start + 1].map { |year| "#{year}-#{year + 1}" }
  end
end
