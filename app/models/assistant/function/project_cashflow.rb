# ProjectCashflow — the coming months for the cash accounts (or one account):
# the balance after the last imported row, the last 3 full months repeated day by day, the
# payments the user names, and the balance after each month. Asked how an
# account would look over the next months, the model copied the same months of
# last year, with last year's labels, and lost the amounts from earlier turns.
class Assistant::Function::ProjectCashflow < Assistant::Function
  BASE_MONTHS = 3
  MAX_MONTHS_AHEAD = 12

  class << self
    def name
      "project_cashflow"
    end

    def description
      <<~INSTRUCTIONS
        Use this for "can we afford ...", "how will our cash (or an account) look
        over the next months" and "what is left after a payment".
        Parameters:
        - account (optional): one account's name or id; without it, all cash accounts together.
        - through_month: the last month to show, "YYYY-MM" (default 3 months ahead).
        - planned: payments or money in the user names, each { month: "YYYY-MM",
          amount (the size, always positive), kind ("payment" for money the user
          pays; "income" for money the user receives), note }.
          Also a deposit the user pays (for a trip, a booking or a purchase) is a payment,
          as is the rest paid later. Include the amounts from earlier turns of the chat.
        A month name the user gives without a year is the next such month from
        today. A month that is already past moves on to the same month of the
        coming year, and month_notes says so; the projection always runs to
        the last planned payment. Call it once; do not ask the user which year.
        Returns say_first (one line: the data date, the projection start and
        the base months; start the answer with it, word for word),
        month_notes (months that were moved on, if any),
        data_as_of (the last imported transaction and the start date),
        start_balance, base (the months it repeats, day by day), one row per
        month with its real year (expected_in, expected_out, planned_out, net,
        end_balance, lowest_in_month with its day), lowest_balance (the low point between
        paydays, with its day, and whether it stays above $0), and
        months_covered (a sentence: the cash cover at the end, in months of
        the base spending, with and without the planned payments).
        Quote these figures; do not project months yourself. Give the low
        point and the margin, and leave the decision to the user: do not say
        "you can afford" or "you cannot afford".
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      properties: {
        account: { type: "string", description: "Account name or id; leave out for all cash accounts" },
        through_month: { type: "string", description: "Last month to show, YYYY-MM" },
        planned: {
          type: "array",
          description: "Payments or income the user names; amount is the size, kind says payment or income",
          # The model chose the sign itself and sent a trip deposit as money in;
          # with out/in it still sent one as "in", so the kinds are named plainly.
          items: {
            type: "object",
            properties: {
              month: { type: "string" },
              amount: { type: "number" },
              kind: { type: "string", enum: %w[payment income], description: "payment: the user pays it (a deposit is a payment); income: the user receives it" },
              note: { type: "string" }
            },
            required: %w[month amount kind]
          }
        }
      }
    )
  end

  def call(params = {})
    accounts = scope(params["account"])
    return accounts if accounts.is_a?(Hash)

    today = Date.current
    data_date = last_data_date(accounts, today)
    start = [ data_date ? data_date + 1 : today, today.beginning_of_month ].max
    first_month = start.beginning_of_month
    notes = []
    asked = parse_month(params["through_month"])
    last = asked ? forward(asked, first_month, notes) : (first_month >> BASE_MONTHS)
    planned = planned_by_month(params["planned"], first_month, notes)
    last = [ last, *planned.keys ].max
    last = [ last, first_month >> MAX_MONTHS_AHEAD ].min
    ins, outs, by_month = day_profile(accounts, first_month)
    currency = family.currency

    balance = accounts.sum { |a| a.balance.to_d }
    start_balance = balance
    lowest = [ balance, nil ]
    rows = []
    month = first_month
    while month <= last
      from = month == first_month ? start : month
      plan = planned.fetch(month, [])
      plan_out = plan.sum { |p| p[:amount] }
      month_in = 0.to_d
      month_out = 0.to_d
      balance -= plan_out
      opening = balance
      (from..month.end_of_month).each do |day|
        day_in, day_out = day_amounts(ins, outs, day)
        month_in += day_in
        month_out += day_out
        balance += day_in - day_out
      end
      month_in = month_in.round(2)
      month_out = month_out.round(2)
      month_low = month_low_point(by_month, month, from, opening, balance)
      lowest = month_low + [ balance ] if month_low.first < lowest.first
      rows << {
        month: month == first_month ? "#{month.strftime('%b %Y')} (rest of month, from #{start.strftime('%-d %b')})" : month.strftime("%b %Y"),
        expected_in: money(month_in, currency),
        expected_out: money(month_out, currency),
        planned_out: money(plan_out, currency),
        planned: plan.map { |p| "#{p[:note].presence || 'payment'}: #{money(p[:amount], currency)}" },
        net: money(month_in - month_out - plan_out, currency),
        end_balance: money(balance, currency),
        lowest_in_month: "#{money(month_low.first, currency)} on about #{month_low.last.strftime('%-d %b %Y')}"
      }
      month = month >> 1
    end

    base_out = outs.values.sum.round(2) # outs already holds the mean of the base months
    base_label = "the #{BASE_MONTHS} full months #{(first_month << BASE_MONTHS).strftime('%b %Y')} to #{(first_month << 1).strftime('%b %Y')}"
    result = {
      say_first: say_first(data_date, start, base_label),
      month_notes: notes.uniq,
      accounts: accounts.map(&:name),
      data_as_of: data_as_of(data_date, start),
      start_balance: money(start_balance, currency),
      base: "mean of #{base_label}, day by day, one-off rows left out",
      months: rows,
      lowest_balance: lowest_text(lowest, currency),
      end_balance: rows.last && rows.last[:end_balance]
    }
    result[:months_covered] = months_covered(last, balance, planned_total(planned, last), base_out) if base_out.positive?
    result[:how] = "Each day repeats the mean of the same day of the month in the base months, so pay and bills fall on their usual days. The low point of each month is its opening balance plus the deepest dip of any base month, with the real days of that month, so pay that came on different days does not hide it. Planned payments count on the first day of their month. It is an estimate from recent months, not a forecast of changes the user has not named."
    result
  end

  private
    def scope(raw)
      lookup = Assistant::Function::GetAccountMonths.new(user)
      if raw.present?
        account = lookup.find_account(raw)
        return { error: "No account named #{raw.to_s.inspect}.", accounts: user.accessible_accounts.visible.map(&:name) } unless account

        return [ account ]
      end
      group = family.balance_sheet(user: user).assets.account_groups.find { |g| g.key == "depository" }
      ids = group ? group.accounts.map(&:id) : []
      user.accessible_accounts.visible.where(id: ids).to_a
    end

    def last_data_date(accounts, today)
      Entry.where(account_id: accounts.map(&:id), entryable_type: "Transaction").where("date <= ?", today).maximum(:date)
    end

    def data_as_of(data_date, start)
      return "No transactions found in these accounts; the projection starts on #{start.strftime('%-d %b %Y')}." unless data_date

      text = "Transactions in Sure run up to #{data_date.strftime('%-d %b %Y')}; the projection starts on #{start.strftime('%-d %b %Y')}."
      text += " Rows after #{data_date.strftime('%-d %b %Y')} are missing, so the start balance may be out of date." if start > data_date + 1
      text
    end

    # Mean money in and out for each day of the month (1..31) over the base months.
    def day_profile(accounts, first_month)
      ins = Hash.new(0.to_d)
      outs = Hash.new(0.to_d)
      by_month = {}
      starts = (1..BASE_MONTHS).map { |n| first_month << n }
      starts.each do |start|
        days = Hash.new { |h, k| h[k] = [ 0.to_d, 0.to_d ] }
        entries = Entry.where(account_id: accounts.map(&:id), entryable_type: "Transaction", date: start..start.end_of_month)
                       .includes(:entryable).to_a
        moves = own_account_moves(entries)
        entries.each do |entry|
          next if entry.entryable.kind == "one_time" || moves.include?(entry.id)

          target = entry.amount.negative? ? ins : outs
          target[entry.date.day] += entry.amount.abs
          days[entry.date.day][entry.amount.negative? ? 0 : 1] += entry.amount.abs
        end
        by_month[start] = days
      end
      means = [ ins, outs ].map do |sums|
        sums.transform_values { |v| v / BASE_MONTHS }.tap { |mean| mean.default = 0.to_d }
      end
      means + [ by_month ]
    end

    # 9 Dec retest: a low "about 30 Mar", thousands below the month-end, for
    # all cash accounts. A move between two of the projected accounts has an
    # out and an in on the same day; the low takes the out before the in, so
    # the move looked like a payment. A same-day pair of equal and opposite
    # rows in two of these accounts is left out (matched as a transfer or not).
    def own_account_moves(entries)
      ids = Set.new
      entries.group_by { |e| [ e.date, e.amount.abs ] }.each_value do |group|
        outs, ins = group.partition { |e| e.amount.positive? }
        outs.each do |out|
          match = ins.find { |e| e.account_id != out.account_id && ids.exclude?(e.id) }
          next unless match

          ids << out.id << match.id
        end
      end
      ids
    end

    # The pay a mean spreads over several days (it came on a different day each
    # month) made the projected low too high and put it on the wrong day. Each
    # base month is walked with its own days from the same day of the month;
    # its deepest dip below the opening balance (money out before money in on
    # each day) is put on the coming month. Returns [balance, date].
    def month_low_point(by_month, month, from, opening, closing)
      dip = 0.to_d
      dip_day = nil
      by_month.each do |start, days|
        # 9 Dec retest: a base month whose pay came early (in the month
        # before) has no money in, and its "dip" ran to its last day, thousands
        # below the month-end. Only a dip before money in of the same month is
        # between paydays; the month-end itself is the closing candidate.
        last_in = (from.day..start.end_of_month.day).select { |d| days.key?(d) && days[d][0].positive? }.max
        next unless last_in

        # 10 Dec retest (hl-2): payments taken before a larger inflow of the
        # same day made a dip the balance never had. A day counts as its net:
        # the balance at the end of the day.
        running = 0.to_d
        (from.day..last_in).each do |d|
          day_in, day_out = days.key?(d) ? days[d] : [ 0, 0 ]
          running += day_in - day_out
          if running < dip
            dip = running
            dip_day = d
          end
        end
      end
      candidates = [ [ opening, from ], [ closing, month.end_of_month ] ]
      candidates << [ opening + dip, month + ([ dip_day, month.end_of_month.day ].min - 1) ] if dip_day
      candidates.min_by(&:first)
    end

    # The answer gave the low point but not whether it stays above $0. Above $0
    # the margin is the low itself, so the amount is not repeated.
    # 9 Dec retest: the low point's balance did not match the month-end in
    # the same answer. The low comes from the real days of a base month, the
    # month-end from the mean, so a low inside a month names its month-end too.
    def lowest_text(lowest, currency)
      value, day, month_end = lowest
      where = day ? "on about #{day.strftime('%-d %b %Y')} (lowest point between paydays)" : "(the start balance)"
      side = value.negative? ? "it goes about #{money(value.abs, currency)} below $0" : "it stays above $0"
      text = "#{money(value, currency)} #{where}; #{side}"
      text += "; #{day.strftime('%b %Y')} ends at #{money(month_end, currency)}" if day && month_end && value != month_end
      text
    end

    # The answer gave the same cover before and after a payment: the result had
    # only the value after it.
    def months_covered(last, balance, planned_sum, base_out)
      text = "At the end of #{last.strftime('%b %Y')} the cash covers about #{(balance / base_out).round(1)} months of the base spending"
      text += "; without the planned payments it would cover about #{((balance + planned_sum) / base_out).round(1)} months" unless planned_sum.zero?
      "#{text}."
    end

    def planned_total(planned, last)
      planned.select { |month, _| month <= last }.values.flatten.sum { |p| p[:amount] }
    end

    # A month before the projection start ("February" taken as last February)
    # gave only the rest of this month and dropped the payment, with no word
    # why. It moves on to the same month of the coming year, and a note says so.
    def forward(month, first_month, notes)
      moved = month
      moved = moved >> 12 while moved < first_month
      notes << "#{month.strftime('%b %Y')} is past; shown as #{moved.strftime('%b %Y')}." if moved != month
      moved
    end

    def say_first(data_date, start, base_label)
      data = data_date ? "Data up to #{data_date.strftime('%-d %b %Y')}" : "No transactions found"
      "#{data}; projection from #{start.strftime('%-d %b %Y')}; an estimate from #{base_label}, not a forecast."
    end

    # A day past the end of a short month (the 31st in a 30-day month) folds into its last day.
    def day_amounts(ins, outs, day)
      days = day.day == day.end_of_month.day ? (day.day..31) : [ day.day ]
      [ days.sum { |d| ins[d] }, days.sum { |d| outs[d] } ]
    end

    def planned_by_month(raw, first_month, notes)
      list = raw.is_a?(String) ? (JSON.parse(raw) rescue []) : Array(raw)
      list.each_with_object(Hash.new { |h, k| h[k] = [] }) do |item, by_month|
        item = item.to_h.stringify_keys
        month = parse_month(item["month"])
        next unless month

        by_month[forward(month, first_month, notes)] << { amount: signed_amount(item), note: item["note"].to_s }
      end
    end

    # Positive is money out. The kind decides the sign; an item without
    # one keeps the sign it came with.
    def signed_amount(item)
      amount = item["amount"].to_d
      case item["kind"].to_s.downcase
      when "payment" then amount.abs
      when "income" then -amount.abs
      else amount
      end
    end

    def parse_month(raw)
      return nil if raw.blank?

      Date.strptime(raw.to_s[0, 7], "%Y-%m").beginning_of_month
    rescue Date::Error
      nil
    end

    def money(value, currency)
      Money.new(value, currency).format
    end
end
