# A month's Jeevika Jankar bill can be approved only until a set day of the
# next month (Bill Approval Deadline page), or the month's own last date from
# the Month-wise list. No day saved means no lock. Approvers whose position
# (the part in brackets of "Prabhajot Singh (PD-Finance)") is in the open list
# can approve at any time.
module BillApprovalDeadline
  SLUG = "bill-approval-deadline".freeze
  DAY_SETTING = "bill_approval_deadline_day".freeze
  MONTH_DATES_SETTING = "bill_approval_month_deadlines".freeze
  POSITIONS_SETTING = "bill_approval_open_positions".freeze
  # Used until the open list is first saved.
  DEFAULT_OPEN_POSITIONS = ["PD-Finance", "PMC-Operation"].freeze

  module_function

  # Saved day (1-28), or nil when no approval deadline is set.
  def day
    value = AppSetting.value_for(DAY_SETTING).to_s.strip
    value.match?(/\A\d+\z/) && value.to_i.between?(1, 28) ? value.to_i : nil
  rescue StandardError => e
    Rails.logger.warn("Bill approval deadline read failed: #{e.class}: #{e.message}")
    nil
  end

  def setting
    AppSetting.ready? ? AppSetting.find_by(key: DAY_SETTING) : nil
  end

  def month_list
    MonthDeadlineList.new(MONTH_DATES_SETTING)
  end

  def open_positions
    raw = AppSetting.value_for(POSITIONS_SETTING)
    return DEFAULT_OPEN_POSITIONS.dup if raw.nil?

    list = JSON.parse(raw)
    list.is_a?(Array) ? list.map { |value| value.to_s.strip }.compact_blank.uniq : DEFAULT_OPEN_POSITIONS.dup
  rescue StandardError => e
    Rails.logger.warn("Bill approval open positions read failed: #{e.class}: #{e.message}")
    DEFAULT_OPEN_POSITIONS.dup
  end

  def store_open_positions!(positions, updated_by: nil)
    AppSetting.store!(POSITIONS_SETTING, positions.map { |value| value.to_s.strip }.compact_blank.uniq.to_json, updated_by: updated_by)
  end

  # "Prabhajot Singh (PD-Finance)" -> "PD-Finance"
  def position_of(approver_label)
    approver_label.to_s[/\(([^()]*)\)\s*\z/, 1].to_s.strip
  end

  # "PD-Finance" and "PD Finance" match; the approval master spells
  # PMC-Operation as "PMC-Oprection", so that spelling matches too.
  def position_key(value)
    value.to_s.downcase.gsub(/[^a-z0-9]/, "").gsub("oprection", "operation")
  end

  def position_open?(approver_label, positions = open_positions)
    key = position_key(position_of(approver_label))
    key.present? && positions.any? { |position| position_key(position) == key }
  end

  # The bill's month as [year, month]: January-March belong to the second
  # year of the financial year; with no year, the month's latest occurrence
  # up to today.
  def bill_month(month_name, financial_year, today: Date.current)
    month = MonthDeadlineList::MONTHS.index(month_name.to_s.strip.downcase)
    return if month.nil?

    month += 1
    start_year = financial_year.to_s[/\b\d{4}\b/]&.to_i
    year = if start_year
      start_year + (month < 4 ? 1 : 0)
    else
      month <= today.month ? today.year : today.year - 1
    end
    [year, month]
  end

  # Last date the month's bills can be approved, or nil for no lock.
  def last_date(month_name, financial_year, today: Date.current, deadline_day: day, dates: month_list.dates)
    year, month = bill_month(month_name, financial_year, today: today)
    return if month.nil?

    own_date = dates[format("%04d-%02d", year, month)]
    return Date.iso8601(own_date) if own_date.present?
    return if deadline_day.nil?

    Date.new(year, month, 1).next_month.change(day: deadline_day)
  end

  # English message when this approver can no longer approve the bill, else nil.
  def lock_message(month_name, financial_year, approver_label, today: Date.current)
    return if position_open?(approver_label)

    date = last_date(month_name, financial_year, today: today)
    return unless date && today > date

    year, month = bill_month(month_name, financial_year, today: today)
    "Approval for #{Date::MONTHNAMES[month]} #{year} bills closed on #{date.strftime('%d %B %Y')}."
  end
end
