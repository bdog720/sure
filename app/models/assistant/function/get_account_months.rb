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
        Quote each month's figures and its end_balance as given.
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
      sums = month_sums(account, start)
      balance = account.balances.where("date <= ?", finish).order(date: :desc).first

      {
        month: start.strftime("%b %Y"),
        transferred_in: money(sums[:transferred_in], account),
        spent: money(sums[:spent], account),
        transferred_out: money(sums[:transferred_out], account),
        other_money_in: money(sums[:other_money_in], account),
        end_balance: balance ? money(balance.balance, account) : "unknown",
        end_balance_date: balance&.date
      }
    end

    def unconfirmed_rows(account, from, to)
      ids = account.entries.where(date: from..to, entryable_type: "Transaction").pluck(:entryable_id)
      Transfer.where(status: "pending").where("inflow_transaction_id IN (:ids) OR outflow_transaction_id IN (:ids)", ids: ids).count
    end

    def money(value, account)
      Money.new(value || 0, account.currency).format
    end
end
