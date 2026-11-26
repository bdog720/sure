# ProjectCashflow — the coming months for the cash accounts (or one account):
# today's balance, a base of the last 3 full months repeated each month, the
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
          amount (positive = money out, negative = money in), note }. Include the
          amounts from earlier turns of the chat.
        Returns start_balance (today), base (the months it repeats), one row per
        month with its real year (expected_in, expected_out, planned_out, net,
        end_balance), lowest_balance, and months_covered at the end.
        Quote these figures; do not project months yourself.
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
          description: "Payments the user names: amount positive for money out, negative for money in",
          items: {
            type: "object",
            properties: { month: { type: "string" }, amount: { type: "number" }, note: { type: "string" } }
          }
        }
      }
    )
  end

  def call(params = {})
    accounts = scope(params["account"])
    return accounts if accounts.is_a?(Hash)

    this_month = Date.current.beginning_of_month
    last = parse_month(params["through_month"]) || (this_month >> BASE_MONTHS)
    last = [ [ last, this_month ].max, this_month >> MAX_MONTHS_AHEAD ].min
    base_in, base_out = base(accounts, this_month)
    planned = planned_by_month(params["planned"])
    currency = family.currency

    balance = accounts.sum { |a| a.balance.to_d }
    start_balance = balance
    lowest = [ balance, nil ]
    rows = []
    month = this_month
    while month <= last
      share = month == this_month ? remaining_share : 1
      exp_in = (base_in * share).round(2)
      exp_out = (base_out * share).round(2)
      plan = planned.fetch(month, [])
      plan_out = plan.sum { |p| p[:amount] }
      net = exp_in - exp_out - plan_out
      balance += net
      lowest = [ balance, month ] if balance < lowest.first
      rows << {
        month: month == this_month ? "#{month.strftime('%b %Y')} (rest of month)" : month.strftime("%b %Y"),
        expected_in: money(exp_in, currency),
        expected_out: money(exp_out, currency),
        planned_out: money(plan_out, currency),
        planned: plan.map { |p| "#{p[:note].presence || 'payment'}: #{money(p[:amount], currency)}" },
        net: money(net, currency),
        end_balance: money(balance, currency)
      }
      month = month >> 1
    end

    result = {
      accounts: accounts.map(&:name),
      start_balance: money(start_balance, currency),
      base: "mean of the #{BASE_MONTHS} full months #{(this_month << BASE_MONTHS).strftime('%b %Y')} to #{(this_month << 1).strftime('%b %Y')}, one-off rows left out",
      months: rows,
      lowest_balance: lowest.last ? "#{money(lowest.first, currency)} at the end of #{lowest.last.strftime('%b %Y')}" : money(lowest.first, currency),
      end_balance: rows.last && rows.last[:end_balance]
    }
    result[:months_covered] = (balance / base_out).round(1).to_s if base_out.positive?
    result[:how] = "Each month repeats the base and adds the planned payments. It is an estimate from recent months, not a forecast of changes the user has not named."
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

    def base(accounts, this_month)
      lookup = Assistant::Function::GetAccountMonths.new(user)
      starts = (1..BASE_MONTHS).map { |n| this_month << n }
      totals = starts.map do |start|
        accounts.map { |a| lookup.month_sums(a, start, skip_one_time: true) }
      end.flatten
      money_in = totals.sum { |s| s[:other_money_in] + s[:transferred_in] }
      money_out = totals.sum { |s| s[:spent] + s[:transferred_out] }
      [ (money_in / BASE_MONTHS).round(2), (money_out / BASE_MONTHS).round(2) ]
    end

    def planned_by_month(raw)
      list = raw.is_a?(String) ? (JSON.parse(raw) rescue []) : Array(raw)
      list.each_with_object(Hash.new { |h, k| h[k] = [] }) do |item, by_month|
        item = item.to_h.stringify_keys
        month = parse_month(item["month"])
        next unless month

        by_month[month] << { amount: item["amount"].to_d, note: item["note"].to_s }
      end
    end

    def parse_month(raw)
      return nil if raw.blank?

      Date.strptime(raw.to_s[0, 7], "%Y-%m").beginning_of_month
    rescue Date::Error
      nil
    end

    def remaining_share
      days = Date.current.end_of_month.day
      ((days - Date.current.day + 1).to_d / days)
    end

    def money(value, currency)
      Money.new(value, currency).format
    end
end
