# Targets for a month can be given on Target Mapping only until a set day of
# that month (saved on the Target Mapping Deadline page, else the 7th).
# January targets close after 7 January.
module TargetMappingDeadline
  SLUG = "target-mapping-deadline".freeze
  SETTING = "target_mapping_deadline_day".freeze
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

  # Last date for the month's targets. The year is the Completion Date's (it
  # must fall in the chosen month), else the occurrence of that month nearest
  # today - the same year the page's Completion Date picker uses.
  def last_date(month_name, completion_date: nil, today: Date.current, deadline_day: day)
    month = MONTHS.index(month_name.to_s.strip.split(/\s+/).first.to_s.downcase)
    return if month.nil?

    month += 1
    year = if completion_date.respond_to?(:month) && completion_date.month == month
      completion_date.year
    else
      [today.year - 1, today.year, today.year + 1].min_by { |candidate| ((candidate - today.year) * 12 + month - today.month).abs }
    end
    Date.new(year, month, deadline_day)
  end

  # English warning when the month's last date has passed, else nil.
  def error_message(month_name, completion_date: nil, today: Date.current)
    date = last_date(month_name, completion_date: completion_date, today: today)
    return unless date && today > date

    "The last date to give targets for #{Date::MONTHNAMES[date.month]} #{date.year} was #{date.strftime('%d %B %Y')}. Target submission is closed."
  end
end
