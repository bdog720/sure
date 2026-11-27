# GetAccountMonths — one account's money per full month: transferred in and
# out with the user's own accounts, spent, other money in, and the balance at
# month end. Asked how much was transferred into an account, local models used
# the income statement (which leaves transfers out) and reported 0, and read
# month-end balances off the sparse balance series.
class Assistant::Function::GetAccountMonths < Assistant::Function
  MAX_MONTHS = 12

  class << self
    def name
      "get_account_months"
    end

    def description
      <<~INSTRUCTIONS
        Use this for one account, month by month: how much was transferred in
        from (or out to) the user's own accounts, how much was spent from it,
        other money in, and the balance at the end of each month.
        The income statement leaves transfers out, so do not use it for this.

        Parameters: account (name or id, from get_accounts) and months (the
        last N full months, 1 to #{MAX_MONTHS}, default 3).
        Quote in_words for each month: one sentence in plain words with the
        start balance, every line that is not $0.00 and the end balance. Do
        not use the field names (for example other_money_in) in the answer.
        Quote every line that is not $0.00, so that start_balance +
        transferred_in + other_money_in - spent - transferred_out +
        other_change = end_balance.
        other_change is a balance change that no transaction explains (for
        example a balance update). A month with end_balance "none: ..." is
        before the account opened; say so.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: [ "account" ],
      properties: {
        account: { type: "string", description: "Account name or id" },
        months: { type: "integer", description: "Number of full months before this month", minimum: 1, maximum: MAX_MONTHS }
      }
    )
  end

  def call(params = {})
    account = find_account(params["account"])
    return { error: "No account named #{params['account'].to_s.inspect}.", accounts: user.accessible_accounts.visible.map(&:name) } unless account

    count = params["months"].to_i.clamp(1, MAX_MONTHS)
    starts = (1..count).map { |n| Date.current.beginning_of_month << n }.reverse
    rows = starts.map { |start| month_row(account, start) }
    unconfirmed = unconfirmed_rows(account, starts.first, starts.last.end_of_month)

    result = {
      account: account.name,
      label: "the #{count} full months #{starts.first.strftime('%b %Y')} to #{starts.last.strftime('%b %Y')}",
      months: rows,
      how: "transferred_in and transferred_out are confirmed transfers with the user's own accounts; spent is other money out; " \
           "end_balance is the balance on end_balance_date."
    }
    result[:unconfirmed_transfers] = "#{unconfirmed} row#{'s' unless unconfirmed == 1} in transfers Sure matched that the user has not confirmed; they count as spent or other money in until confirmed." if unconfirmed.positive?
    result
  end

  # Money in and out of one account over one month, by kind. Used by
  # project_cashflow too, which leaves one-off rows out of its base.
  def month_sums(account, start, skip_one_time: false)
    entries = account.entries.where(date: start..start.end_of_month, entryable_type: "Transaction").includes(:entryable)
    sums = Hash.new(0.to_d)
    entries.each do |entry|
      next if skip_one_time && entry.entryable.kind == "one_time"

      transfer = entry.entryable.transfer?
      key = if entry.amount.negative?
        transfer ? :transferred_in : :other_money_in
      else
        transfer ? :transferred_out : :spent
      end
      sums[key] += entry.amount.abs
    end
    sums
  end

  def find_account(raw)
    accounts = user.accessible_accounts.visible
    account = accounts.find_by(id: raw.to_s) if raw.to_s.match?(/\A[0-9a-f-]{36}\z/)
    account || accounts.find { |a| a.name.casecmp?(raw.to_s.strip) }
  end

  private
    def month_row(account, start)
      finish = start.end_of_month
      opened = opened_on(account)
      if opened && opened > finish
        return { month: start.strftime("%b %Y"), end_balance: "none: the account did not exist yet (opened #{opened.strftime('%-d %b %Y')})" }
      end

      sums = month_sums(account, start)
      balance = account.balances.where("date <= ?", finish).order(date: :desc).first
      before = account.balances.where("date < ?", start).order(date: :desc).first
      start_value = before ? before.balance.to_d : (opened && opened >= start ? 0.to_d : nil)

      row = {
        month: start.strftime("%b %Y"),
        start_balance: start_value ? money(start_value, account) : "unknown",
        transferred_in: money(sums[:transferred_in], account),
        other_money_in: money(sums[:other_money_in], account),
        spent: money(sums[:spent], account),
        transferred_out: money(sums[:transferred_out], account),
        end_balance: balance ? money(balance.balance, account) : "unknown",
        end_balance_date: balance&.date
      }
      # A balance update, or money that is not a transaction, moves the balance
      # with no line; without this the lines did not add up to end_balance.
      other_change = nil
      if start_value && balance && account.classification == "asset"
        flows = sums[:transferred_in] + sums[:other_money_in] - sums[:spent] - sums[:transferred_out]
        other_change = balance.balance.to_d - start_value - flows
        row[:other_change] = money(other_change, account)
      end
      # First after the month: the model listed the separate fields as bullets
      # and left the start balance out.
      { month: row[:month], in_words: in_words(account, start_value, sums, balance&.balance&.to_d, other_change) }.merge(row.except(:month))
    end

    # The answer used field names, left out a transfer out and gave no start
    # balance. One sentence in plain words, every line that is not zero.
    def in_words(account, start_value, sums, end_value, other_change)
      parts = [ "Start #{start_value ? money(start_value, account) : 'unknown'}" ]
      [
        [ "+ transferred in", sums[:transferred_in] ],
        [ "+ other money in (not a transfer)", sums[:other_money_in] ],
        [ "- spent", sums[:spent] ],
        [ "- transferred out", sums[:transferred_out] ]
      ].each { |label, value| parts << "#{label} #{money(value, account)}" unless value.to_d.zero? }
      if other_change && !other_change.zero?
        parts << "#{other_change.negative? ? '-' : '+'} other change #{money(other_change.abs, account)}"
      end
      "#{parts.join(' ')} = end #{end_value ? money(end_value, account) : 'unknown'}"
    end

    def opened_on(account)
      [ account.balances.minimum(:date), account.entries.minimum(:date) ].compact.min
    end

    def unconfirmed_rows(account, from, to)
      ids = account.entries.where(date: from..to, entryable_type: "Transaction").pluck(:entryable_id)
      Transfer.where(status: "pending").where("inflow_transaction_id IN (:ids) OR outflow_transaction_id IN (:ids)", ids: ids).count
    end

    def money(value, account)
      Money.new(value || 0, account.currency).format
    end
end
