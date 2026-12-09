class Assistant::Function::GetRecurringTransactions < Assistant::Function
  MAX_RESULTS = 200

  class << self
    def name
      "get_recurring_transactions"
    end

    def description
      <<~INSTRUCTIONS
        Lists detected and manual recurring transactions (subscriptions, salaries,
        recurring bills and transfers) with expected amounts and next expected dates.

        Great for questions like: What subscriptions am I paying for? What bills are
        coming up this month? How much recurring spend do I have?

        `status` defaults to "active". Pass `upcoming_within_days` to only see items
        expected between today and that many days from now (overdue items appear
        when no window is given). totals_by_currency sums active items excluding
        transfers, which move money between the user's own accounts.

        The default call also gives:
        Each row has set_up_in_sure: only rows with "yes" are set up in Sure.
        - suggested_by_sure: bills Sure detected that the user has not
          confirmed. They are real bills; say they are unconfirmed, and do not
          list them as set up in Sure.
          suggested_income_by_sure holds detected income (not bills).
        - bills_from_history: payees paid 3 or more times in the last 90 days
          that neither list has, with a fixed amount or a monthly cadence
          (for example weekly childcare, a monthly power bill). They are not
          set up in Sure. Never call them confirmed. Each has last_date and an
          estimated next_expected_date; for "when is it next due", quote
          next_expected_date and say it is estimated.
        - left_out_detected_rows: detected rows left out because the reports
          do not count their payments (for example loan interest). Quote its
          in_words sentence as it is, after the bills; never add them to a total.
        - everyday_spending_from_history: weekly or fortnightly payees with
          varying amounts (groceries, dining, fuel). These are not bills.
        - monthly_bills_total: the one monthly bills total, with its parts
          (confirmed, suggested_by_sure, from_history). Quote total for "what
          bills do we pay each month"; never add the parts again.
        Do not offer to create recurring items unless the user asks.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: [],
      properties: {
        status: {
          type: "string",
          enum: [ "active", "inactive", "all" ],
          description: "Filter by status (defaults to active)"
        },
        upcoming_within_days: {
          type: "integer",
          minimum: 1,
          maximum: 365,
          description: "Only include items whose next expected date falls within this many days"
        }
      }
    )
  end

  def call(params = {})
    scope = family.recurring_transactions
      .accessible_by(user)
      .includes(:merchant, :account, :destination_account)

    status = params["status"].presence_in([ "active", "inactive", "all" ]) || "active"
    scope = scope.where(status: status) unless status == "all"

    if params["upcoming_within_days"].present?
      days = params["upcoming_within_days"].to_i.clamp(1, 365)
      # A forward-looking window: overdue items (past next_expected_date)
      # appear in unwindowed calls, not inside "the next N days".
      scope = scope.where(next_expected_date: Date.current..days.days.from_now.to_date)
    end

    total_count = scope.count
    rows = scope.order(status: :asc, next_expected_date: :asc).limit(MAX_RESULTS).to_a

    result = {
      as_of_date: Date.current,
      total_results: total_count,
      truncated: total_count > MAX_RESULTS,
      recurring_transactions: rows.map { |rt| serialize(rt) },
      totals_by_currency: totals_by_currency(scope)
    }

    # The default (active) list only: "all", "inactive" or a date window asks for that list alone.
    if status == "active" && params["upcoming_within_days"].blank?
      all_suggested = family.recurring_transactions.accessible_by(user).where(status: "suggested")
        .includes(:merchant, :account, :destination_account)
      # A detected row whose payments the reports leave out (excluded loan interest, for
      # example) is not a bill: the reports count that money another way.
      not_counted = all_suggested.select { |rt| payments_not_counted_in_reports?(rt) }
      not_counted_ids = not_counted.map(&:id)
      # A count only, and the model listed them as payments; a list of names
      # did the same. The real-data retests then missed the loan interest the
      # Recurring page shows, so each row is one sentence to quote, outside
      # every total.
      result[:left_out_detected_rows] = {
        count: not_counted_ids.size,
        reason: "detected rows whose payments the reports leave out (for example excluded loan interest); not bills, not in any total",
        in_words: (not_counted.map { |rt| left_out_sentence(rt) }.join(" ") if not_counted.any?)
      }.compact
      all_suggested = all_suggested.where.not(id: not_counted_ids)
      # Outflows are bills; a negative amount is expected income (a salary).
      suggested = all_suggested.where("recurring_transactions.amount > 0")
      suggested_income = all_suggested.where("recurring_transactions.amount < 0")
      result[:suggested_by_sure] = suggested.order(next_expected_date: :asc).limit(MAX_RESULTS).map { |rt| serialize(rt) }
      result[:suggested_income_by_sure] = suggested_income.order(next_expected_date: :asc).limit(MAX_RESULTS).map { |rt| serialize(rt) }

      known = (rows + all_suggested.to_a).flat_map { |rt| [ rt.name, rt.merchant&.name ] }.compact
      history = repeat_payments_from_history(known_names: known)
      bills, everyday = history.partition { |p| p[:amount_pattern] == "fixed" || p[:cadence] == "monthly" }
      result[:bills_from_history] = bills.map { |p| p.except(:monthly_value).merge(status: "found in history, not set up in Sure") }
      result[:everyday_spending_from_history] = everyday.map { |p| p.except(:monthly_value) }
      history_bills = bills.sum { |p| p[:monthly_value].round(2) }

      confirmed = family.recurring_transactions.accessible_by(user)
        .where(status: "active", destination_account_id: nil, currency: family.currency)
        .where("recurring_transactions.amount > 0").sum(:amount)
      unconfirmed = suggested.where(destination_account_id: nil, currency: family.currency).sum(:amount)
      # One total with named parts: with several totals a small model added a part twice.
      result[:monthly_bills_total] = {
        confirmed: Money.new(confirmed, family.currency).format,
        suggested_by_sure: Money.new(unconfirmed, family.currency).format,
        from_history: Money.new(history_bills, family.currency).format,
        total: Money.new(confirmed + unconfirmed + history_bills, family.currency).format,
        how: "total = confirmed + suggested_by_sure + from_history. Quote total; do not add the parts again."
      }
    end

    result
  end

  private
    SET_UP = { "active" => "yes", "suggested" => "no: suggested by Sure, not confirmed", "inactive" => "no: stopped in Sure" }.freeze

    def serialize(recurring)
      next_date, note = next_payment_date(recurring.next_expected_date)
      {
        id: recurring.id,
        name: recurring.name || recurring.merchant&.name,
        amount: recurring.amount_money.format,
        expected_amount_range: expected_amount_range(recurring),
        currency: recurring.currency,
        status: recurring.status,
        set_up_in_sure: SET_UP.fetch(recurring.status, recurring.status),
        expected_day_of_month: recurring.expected_day_of_month,
        next_expected_date: next_date,
        next_date_note: note,
        last_occurrence_date: recurring.last_occurrence_date,
        occurrence_count: recurring.occurrence_count,
        is_manual: recurring.manual?,
        is_transfer: recurring.transfer?,
        account: account_ref(recurring.account),
        destination_account: account_ref(recurring.destination_account)
      }.compact
    end

    def left_out_sentence(recurring)
      next_date, = next_payment_date(recurring.next_expected_date)
      parts = [ recurring.amount_money.format, "monthly", ("next #{next_date.iso8601}" if next_date) ].compact
      "Sure also suggests #{recurring.name || recurring.merchant&.name} (#{parts.join(', ')}; suggested by Sure, not confirmed). "         "Its payments are left out of the reports, so it is not a bill in any total."
    end

    # The model quoted Sure's next_expected_date as the next payment after the
    # date had passed. Monthly steps, as the detector uses.
    def next_payment_date(date)
      return [ date, nil ] if date.nil? || date >= Date.current

      rolled = date
      rolled = rolled >> 1 while rolled < Date.current
      [ rolled, "Sure expected a payment on #{date.iso8601}; that date has passed. #{rolled.iso8601} is the next expected date after today." ]
    end

    def account_ref(account)
      return nil if account.nil?

      { id: account.id, name: account.name }
    end

    def expected_amount_range(recurring)
      [ recurring.expected_amount_min_money&.format, recurring.expected_amount_max_money&.format ].compact.presence
    end

    # Transfers are excluded: money moving between the user's own accounts is
    # not recurring spend, however regular it is. Summed over the full
    # filtered scope (not the displayed rows) so a truncated list never
    # reports a partial sum as the total.
    def totals_by_currency(scope)
      sum_by_currency(scope.where(status: "active", destination_account_id: nil))
    end

    def sum_by_currency(scope)
      scope.group(:currency)
        .sum(:amount)
        .each_with_object({}) { |(currency, sum), totals| totals[currency] = Money.new(sum, currency).format }
    end

    HISTORY_LOOKBACK = 90.days
    HISTORY_MIN_OCCURRENCES = 3
    # Median gap in days => cadence and payments per month.
    CADENCES = [
      [ 4..10, "weekly", 52.0 / 12 ],
      [ 11..17, "fortnightly", 26.0 / 12 ],
      [ 25..35, "monthly", 1.0 ]
    ].freeze

    # Outflows that reports count, grouped by merchant (or name), seen at least
    # 3 times in the lookback window at a regular gap. A fallback for payees the
    # detector does not list (it needs a day-of-month cluster, so it misses
    # weekly payments).
    def repeat_payments_from_history(known_names:)
      known = known_names.map { |n| normalize(n) }.to_set
      scope = Transaction::Search.new(
        family,
        filters: { "start_date" => (Date.current - HISTORY_LOOKBACK).to_s, "end_date" => Date.current.to_s },
        accessible_account_ids: user.accessible_accounts.visible.pluck(:id)
      ).transactions_scope
      scope = Assistant::Function::GetTransactions.counted_in_reports(scope)
        .where("entries.amount > 0").where(entries: { currency: family.currency })

      rows = scope.includes(:merchant, entry: :account).to_a
      groups = rows.group_by { |txn| normalize(txn.merchant&.name || txn.entry.name) }

      payments = groups.filter_map do |key, txns|
        next if txns.size < HISTORY_MIN_OCCURRENCES || known.include?(key)

        dates = txns.map { |t| t.entry.date }.sort
        gap = median(dates.each_cons(2).map { |a, b| (b - a).to_i })
        cadence = CADENCES.find { |range, _, _| range.cover?(gap.round) }
        next unless cadence

        amounts = txns.map { |t| t.entry.amount }
        typical = median(amounts)
        fixed = amounts.all? { |a| (a - typical).abs <= typical * 0.05 }
        monthly = typical * cadence[2]
        {
          name: txns.first.merchant&.name || txns.max_by { |t| t.entry.date }.entry.name,
          cadence: cadence[1],
          amount_pattern: fixed ? "fixed" : "varies",
          occurrences: txns.size,
          typical_amount: Money.new(typical, family.currency).format,
          monthly_equivalent: Money.new(monthly.round(2), family.currency).format,
          last_date: dates.last,
          next_expected_date: next_from_history(dates.last, cadence[1]),
          next_date_note: "estimated from the last payment and the #{cadence[1]} gap; not a date Sure has set up",
          monthly_value: monthly
        }
      end

      payments.sort_by { |p| -p[:monthly_value] }
    end

    # The question asked for the next date; history rows gave only the last one.
    def next_from_history(last, cadence)
      step = { "weekly" => ->(d) { d + 7 }, "fortnightly" => ->(d) { d + 14 }, "monthly" => ->(d) { d >> 1 } }.fetch(cadence)
      date = step.call(last)
      date = step.call(date) while date <= Date.current
      date
    end

    # True when the row's recent payments exist and the reports count none of them.
    def payments_not_counted_in_reports?(recurring)
      name = normalize(recurring.name || recurring.merchant&.name)
      return false if name.blank? || recurring.account.nil?

      recent = Transaction.joins(:entry).where(entries: { account_id: recurring.account_id })
        .where("entries.date >= ?", Date.current - HISTORY_LOOKBACK - 30.days)
        .includes(entry: :account).select { |t| normalize(t.entry.name) == name }
      return false if recent.empty?

      recent.none? { |t| Assistant::Function::GetTransactions.counted_in_reports?(t) }
    end

    def normalize(name)
      name.to_s.downcase.gsub(/[^a-z ]/, " ").squish
    end

    def median(values)
      sorted = values.sort
      mid = sorted.size / 2
      sorted.size.odd? ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2.0
    end
end
