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

  def month_list
    MonthDeadlineList.new(MONTH_DATES_SETTING)
  end

  # Month-wise last dates: { "2026-12" => "2027-01-15" }, newest month first.
  def month_dates
    month_list.dates
  end

  def store_month_date!(month_key, date, updated_by: nil)
    month_list.store!(month_key, date, updated_by: updated_by)
  end

  def remove_month_date!(month_key, updated_by: nil)
    month_list.remove!(month_key, updated_by: updated_by)
  end

  def month_key(financial_year, month_name)
    MonthDeadlineList.month_key(financial_year, month_name)
  end

  def month_key_label(key)
    MonthDeadlineList.label(key)
  end

  def financial_year_options(today = Date.current)
    MonthDeadlineList.financial_year_options(today)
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
