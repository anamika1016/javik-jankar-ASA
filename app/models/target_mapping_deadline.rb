# Targets for a month can be given on Target Mapping only until a set day of
# that month (saved on the Target Mapping Deadline page, else the 7th).
# January targets close after 7 January. The same page can give one month
# (Financial Year + Month) its own last date, e.g. to reopen a past month.
module TargetMappingDeadline
  SLUG = "target-mapping-deadline".freeze
  SETTING = "target_mapping_deadline_day".freeze
  MONTH_DATES_SETTING = "target_mapping_month_deadlines".freeze
  DEFAULT_DAY = 7
  MONTHS = Date::MONTHNAMES.compact.map(&:downcase).freeze

  module_function

  def day
    value = AppSetting.value_for(SETTING).to_s.strip
    value.match?(/\A\d+\z/) && value.to_i.between?(1, 28) ? value.to_i : DEFAULT_DAY
  rescue StandardError => e
    Rails.logger.warn("Target mapping deadline read failed: #{e.class}: #{e.message}")
    DEFAULT_DAY
  end

  def setting
    AppSetting.ready? ? AppSetting.find_by(key: SETTING) : nil
  end

  # Month-wise last dates: { "2026-12" => "2027-01-15" }, newest month first.
  def month_dates
    raw = JSON.parse(AppSetting.value_for(MONTH_DATES_SETTING).presence || "{}")
    return {} unless raw.is_a?(Hash)

    raw.select { |key, value| key.to_s.match?(/\A\d{4}-\d{2}\z/) && (Date.iso8601(value.to_s) rescue false) }
      .sort.reverse.to_h
  rescue StandardError => e
    Rails.logger.warn("Target mapping month deadlines read failed: #{e.class}: #{e.message}")
    {}
  end

  def store_month_date!(month_key, date, updated_by: nil)
    AppSetting.store!(MONTH_DATES_SETTING, month_dates.merge(month_key => date.iso8601).to_json, updated_by: updated_by)
  end

  def remove_month_date!(month_key, updated_by: nil)
    AppSetting.store!(MONTH_DATES_SETTING, month_dates.except(month_key).to_json, updated_by: updated_by)
  end

  # "2026-2027" + "January" -> "2027-01" (the financial year starts in April).
  def month_key(financial_year, month_name)
    start_year = financial_year.to_s[/\b\d{4}\b/]&.to_i
    month = MONTHS.index(month_name.to_s.strip.downcase)
    return if start_year.nil? || month.nil?

    month += 1
    format("%04d-%02d", start_year + (month < 4 ? 1 : 0), month)
  end

  def month_key_label(key)
    year, month = key.to_s.split("-").map(&:to_i)
    "#{Date::MONTHNAMES[month]} #{year}"
  end

  # Previous, current and next financial year, like "2026-2027".
  def financial_year_options(today = Date.current)
    start = today.month >= 4 ? today.year : today.year - 1
    [start - 1, start, start + 1].map { |year| "#{year}-#{year + 1}" }
  end

  # The target month as [year, month]. The year is the Completion Date's (it
  # must fall in the chosen month), else the occurrence of that month nearest
  # today - the same year the page's Completion Date picker uses.
  def target_month(month_name, completion_date: nil, today: Date.current)
    month = MONTHS.index(month_name.to_s.strip.split(/\s+/).first.to_s.downcase)
    return if month.nil?

    month += 1
    year = if completion_date.respond_to?(:month) && completion_date.month == month
      completion_date.year
    else
      [today.year - 1, today.year, today.year + 1].min_by { |candidate| ((candidate - today.year) * 12 + month - today.month).abs }
    end
    [year, month]
  end

  # Last date for the month's targets: its own date from the month-wise list,
  # else the deadline day of that month.
  def last_date(month_name, completion_date: nil, today: Date.current, deadline_day: day, dates: month_dates)
    year, month = target_month(month_name, completion_date: completion_date, today: today)
    return if month.nil?

    own_date = dates[format("%04d-%02d", year, month)]
    own_date.present? ? Date.iso8601(own_date) : Date.new(year, month, deadline_day)
  end

  # English warning when the month's last date has passed, else nil.
  def error_message(month_name, completion_date: nil, today: Date.current)
    year, month = target_month(month_name, completion_date: completion_date, today: today)
    date = last_date(month_name, completion_date: completion_date, today: today)
    return unless date && today > date

    "The last date to give targets for #{Date::MONTHNAMES[month]} #{year} was #{date.strftime('%d %B %Y')}. Target submission is closed."
  end
end
