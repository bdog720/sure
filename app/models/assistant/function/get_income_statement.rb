class Assistant::Function::GetIncomeStatement < Assistant::Function
  include ActiveSupport::NumberHelper

  class << self
    def name
      "get_income_statement"
    end

    def description
      <<~INSTRUCTIONS
        Use this to get income and expense insights by category, for a specific time period

        This is great for answering questions like:
        - What is the user's net income for the current month?
        - What are the user's spending habits?
        - How much income or spending did the user have over a specific time period?

        Spending trends and comparisons:
        - Month over month: pass group_by: "month" for a monthly_series
          (calendar months, unlike get_budget which honors a custom month start).
          Each month has income, expenses, net and expenses_by_category
          (top-level categories, each with its subcategory_totals), so one
          call answers "how much on <category or subcategory> in each of the
          last months"
        - A normal, typical or usual month: quote typical_month and
          its label. It is always the last 12 full months, whatever range you
          ask for; do not use monthly_summary for this.
        - A budget: call suggest_monthly_budget. This tool has no budget lines.
        - Money transferred into or out of one account, or its month-end balance:
          call get_account_months. This tool leaves transfers out.
        - Averages, highest or lowest month for a range the user names:
          group_by: "month" also returns monthly_summary, computed over full
          months only (part months and months before the first transaction are
          left out and named). It has mean, median, highest and lowest month
          for income, expenses and net, and per category (months with no spend
          count as zero). Quote these figures; do not compute your own.
        - Versus the prior period: pass compare_previous_period: true. A range
          of whole calendar months compares with the same number of calendar
          months before it. expense_category_changes lists each category's
          change, largest first.
        - This year vs last year: pass compare_same_period_last_year: true for
          the same dates one year earlier (same_period_last_year).
          "This year" is 1 January of the year in Today's date up to today.
        - data_start_date is the first transaction. When a period starts
          before it, data_note says so: tell the user.
        - Per account: pass account_ids from get_accounts (totals only; the
          category breakdown is family-wide and is omitted with this filter)

        Simple example:

        ```
        get_income_statement({
          start_date: "2024-01-01",
          end_date: "2024-12-31"
        })
        ```
      INSTRUCTIONS
    end
  end

  MAX_MONTH_BUCKETS = 36

  def strict_mode?
    false
  end

  def call(params = {})
    period = Period.custom(start_date: Date.parse(params["start_date"]), end_date: Date.parse(params["end_date"]))

    account_ids = params["account_ids"].presence
    if account_ids
      # Validated against the accounts income/expense totals actually reflect:
      # hidden, excluded-from-reports and tax-advantaged accounts would come
      # back as silent zeros if accepted here.
      eligible = income_statement.eligible_accounts.where(id: account_ids)
      unknown_ids = account_ids.uniq - eligible.pluck(:id)

      if unknown_ids.any?
        return {
          error: "unknown_account_ids",
          message: "Some account ids were not found or are not part of income and expense reporting (hidden, excluded-from-reports and tax-advantaged accounts are not eligible). Call get_accounts for ids and retry once with eligible accounts.",
          unknown_ids: unknown_ids
        }
      end
    end

    # Validate the bucket count before running any aggregation work
    buckets = params["group_by"] == "month" ? month_buckets(period) : nil

    if buckets && buckets.size > MAX_MONTH_BUCKETS
      return {
        error: "too_many_periods",
        message: "That range produces more than #{MAX_MONTH_BUCKETS} monthly buckets. Use a shorter range."
      }
    end

    result = account_ids ? scoped_result(period, account_ids) : full_result(period)
    add_data_coverage(result, period)
    # Near the top, so a small model reads it before the range figures.
    unless account_ids
      note = result.slice(:data_note)
      result.replace(note.merge(typical_month: typical_month).merge(result.except(:data_note)))
    end

    if buckets
      raw = buckets.map { |bucket| bucket_raw(bucket, account_ids) }
      result[:monthly_series] = raw.map { |bucket| format_bucket(bucket) }
      result[:monthly_summary] = monthly_summary(raw)
    end

    result[:previous_period] = previous_period_comparison(period, account_ids) if params["compare_previous_period"]
    if params["compare_same_period_last_year"]
      last_year = Period.custom(start_date: period.start_date.prev_year, end_date: period.end_date.prev_year)
      result[:same_period_last_year] = comparison_with(last_year, period, account_ids)
    end

    result
  rescue Date::Error
    { error: "invalid_date", message: "Dates must be valid and in YYYY-MM-DD format." }
  end

  def params_schema
    build_schema(
      required: [ "start_date", "end_date" ],
      properties: {
        start_date: {
          type: "string",
          description: "Start date for aggregation period in YYYY-MM-DD format"
        },
        end_date: {
          type: "string",
          description: "End date for aggregation period in YYYY-MM-DD format"
        },
        account_ids: {
          type: "array",
          description: "Account UUIDs from get_accounts; scopes totals to those accounts and omits the category breakdown",
          items: { type: "string" },
          minItems: 1,
          uniqueItems: true
        },
        group_by: {
          type: "string",
          enum: [ "none", "month" ],
          description: "Pass \"month\" to add a monthly_series of income/expenses/net and expenses_by_category (with subcategory_totals) per calendar month"
        },
        compare_previous_period: {
          type: "boolean",
          description: "Adds totals for the period immediately before start_date (the same number of calendar months for whole months), with deltas"
        },
        compare_same_period_last_year: {
          type: "boolean",
          description: "Adds totals for the same dates one year earlier, with deltas"
        }
      }
    )
  end

  private
    # Scoped to the requesting user, like get_balance_sheet's. In the assistant
    # and MCP paths there is no session, so Current.user is nil and an unscoped
    # IncomeStatement silently reports family-wide totals.
    def income_statement
      @income_statement ||= family.income_statement(user: user)
    end

    def full_result(period)
      income_data = income_statement.income_totals(period: period)
      expense_data = income_statement.expense_totals(period: period)

      result = {
        currency: family.currency,
        period: {
          start_date: period.start_date,
          end_date: period.end_date
        },
        income: {
          total: format_money(income_data.total),
          by_category: to_ai_category_totals(income_data.category_totals)
        },
        expense: {
          total: format_money(expense_data.total),
          by_category: to_ai_category_totals(expense_data.category_totals)
        },
        insights: get_insights(income_data, expense_data)
      }
      # Families that do not count investing as spending: say where that money went.
      unless family.investment_contributions_as_spending?
        result[:invested] = { total: format_money(income_statement.invested_total(period: period).amount) }
      end
      result
    end

    # Category rollups and family stats are family-wide by construction, so a
    # per-account view reports totals only and says why the breakdown is gone.
    def scoped_result(period, account_ids)
      totals = income_statement.totals_for(period, account_ids: account_ids)

      result = {
        currency: family.currency,
        period: {
          start_date: period.start_date,
          end_date: period.end_date
        },
        account_ids: account_ids,
        income: { total: format_money(totals.income_money.amount), by_category: nil },
        expense: { total: format_money(totals.expense_money.amount), by_category: nil },
        net: format_money(totals.income_money.amount - totals.expense_money.amount),
        breakdown_omitted_reason: "category breakdown is not available with an account filter"
      }
      # Same as full_result, for the selected accounts only.
      unless family.investment_contributions_as_spending?
        result[:invested] = { total: format_money(totals.invested_money.amount) }
      end
      result
    end

    def month_buckets(period)
      cursor = period.start_date

      [].tap do |buckets|
        while cursor <= period.end_date
          bucket_end = [ cursor.end_of_month, period.end_date ].min
          buckets << Period.custom(start_date: cursor, end_date: bucket_end)
          cursor = bucket_end + 1.day
        end
      end
    end

    def bucket_raw(bucket, account_ids)
      totals = income_statement.totals_for(bucket, account_ids: account_ids)
      income = totals.income_money.amount
      expenses = totals.expense_money.amount

      {
        period: bucket,
        income: income,
        expenses: expenses,
        net: income - expenses,
        # Category rollups are family-wide, so a per-account series stays totals only (as scoped_result).
        categories: account_ids ? nil : top_level_expense_categories(bucket),
        subcategories: account_ids ? nil : expense_subcategories(bucket)
      }
    end

    def format_bucket(raw)
      result = {
        start_date: raw[:period].start_date,
        end_date: raw[:period].end_date,
        income: format_money(raw[:income]),
        expenses: format_money(raw[:expenses]),
        net: format_money(raw[:net])
      }
      unless raw[:categories].nil?
        result[:expenses_by_category] = raw[:categories]
          .sort_by { |_, total| -total }
          .map do |name, total|
            subs = raw[:subcategories].fetch(name, []).map { |sub, sub_total| { name: sub, total: format_money(sub_total) } }
            { name: name, total: format_money(total), subcategory_totals: subs }
          end
      end
      result
    end

    # Top-level categories only: a parent's total already includes its subcategories.
    # Roots use subcategory? so a category whose parent is missing stays a root, as
    # IncomeStatement counts it (ported from upstream PR commit 816a65bca).
    def top_level_expense_categories(period)
      spent_expense_categories(period).reject { |ct| ct.category.subcategory? }
        .to_h { |ct| [ ct.category.name, ct.total ] }
    end

    # Parent name => [[subcategory name, total]], largest first.
    def expense_subcategories(period)
      spent = spent_expense_categories(period)
      names = spent.to_h { |ct| [ ct.category.id, ct.category.name ] }
      spent.select { |ct| ct.category.subcategory? && names.key?(ct.category.parent_id) }
        .group_by { |ct| names[ct.category.parent_id] }
        .transform_values { |cts| cts.sort_by { |ct| -ct.total }.map { |ct| [ ct.category.name, ct.total ] } }
    end

    def spent_expense_categories(period)
      income_statement.expense_totals(period: period).category_totals.reject { |ct| ct.total.zero? }
    end

    # Statistics over full calendar months only, so the model quotes figures
    # instead of doing arithmetic (local models get sums and averages wrong).
    def monthly_summary(raw_buckets)
      full, left_out = raw_buckets.partition { |bucket| full_month?(bucket[:period]) }
      months = full.map { |bucket| month_label(bucket[:period]) }

      summary = {
        label: months.empty? ? nil : "the #{months.size} full months #{full.first[:period].start_date.strftime('%b %Y')} to #{full.last[:period].start_date.strftime('%b %Y')} (the range asked for)",
        for_a_normal_month: "Not for a normal, typical or usual month: quote typical_month (mean_expenses, mean_income, mean_net, label) instead.",
        for_a_budget: "Not for a budget: call suggest_monthly_budget instead.",
        full_months: months,
        left_out_months: left_out.map { |bucket| { month: month_label(bucket[:period]), reason: left_out_reason(bucket[:period]) } },
        data_start_date: data_start_date
      }
      return summary if full.empty?

      %i[income expenses net].each do |key|
        summary[key] = series_stats(months, full.map { |bucket| bucket[key] })
      end

      if full.size >= 2
        before, after = full.last(2)
        summary[:latest_change] = {
          from: month_label(before[:period]),
          to: month_label(after[:period]),
          expenses_change: format_money(after[:expenses] - before[:expenses]),
          income_change: format_money(after[:income] - before[:income])
        }
        unless after[:categories].nil?
          summary[:latest_change][:expense_category_changes] = changes_between(before[:categories], after[:categories])
        end
      end

      unless full.first[:categories].nil?
        names = full.flat_map { |bucket| bucket[:categories].keys }.uniq
        summary[:by_category] = names.map do |name|
          values = full.map { |bucket| bucket[:categories].fetch(name, 0) }
          stats = series_stats(months, values).except(:lowest)
          { name: name, total: format_money(values.sum), months_with_spend: values.count { |v| !v.zero? } }
            .merge(stats).merge(mean_value: values.sum / values.size.to_d)
        end.sort_by { |row| -row[:mean_value] }.map { |row| row.except(:mean_value) }
      end

      summary
    end

    def series_stats(months, values)
      pairs = months.zip(values)
      highest = pairs.max_by { |_, value| value }
      lowest = pairs.min_by { |_, value| value }
      {
        mean: format_money((values.sum / values.size.to_d).round(2)),
        median: format_money(median(values)),
        highest: { month: highest[0], amount: format_money(highest[1]) },
        lowest: { month: lowest[0], amount: format_money(lowest[1]) }
      }
    end

    def median(values)
      sorted = values.sort
      mid = sorted.size / 2
      sorted.size.odd? ? sorted[mid] : ((sorted[mid - 1] + sorted[mid]) / 2.to_d).round(2)
    end

    def full_month?(period)
      start = data_start_date
      period.start_date == period.start_date.beginning_of_month &&
        period.end_date == period.start_date.end_of_month &&
        period.end_date < Date.current &&
        start.present? && period.start_date >= start
    end

    def left_out_reason(period)
      start = data_start_date
      return "no transactions yet" if start.nil? || period.end_date < start
      return "data starts #{start}" if period.start_date < start
      "part month"
    end

    def month_label(period)
      period.start_date.strftime("%Y-%m")
    end

    # The first transaction on an account that reports count.
    def data_start_date
      return @data_start_date if defined?(@data_start_date)

      @data_start_date = Entry.where(account_id: income_statement.eligible_accounts.select(:id), entryable_type: "Transaction")
        .minimum(:date)
    end

    # The note goes first in the hash, so a small model reads it before the figures.
    def add_data_coverage(result, period)
      start = data_start_date
      if start.present? && period.start_date < start
        covered = [ (period.end_date - start).to_i + 1, 0 ].max
        note = "No transactions before #{start}: this period has data for #{covered} of #{period.days} days. "                "Say this before comparing it with a period that has full data."
        result.replace({ data_note: note }.merge(result))
      end
      result[:data_start_date] = start
    end

    def previous_period_comparison(period, account_ids)
      comparison_with(previous_period_for(period), period, account_ids)
    end

    def comparison_with(previous, period, account_ids)
      current_totals = income_statement.totals_for(period, account_ids: account_ids)
      previous_totals = income_statement.totals_for(previous, account_ids: account_ids)

      comparison = {
        start_date: previous.start_date,
        end_date: previous.end_date,
        income: format_money(previous_totals.income_money.amount),
        expenses: format_money(previous_totals.expense_money.amount),
        net: format_money(previous_totals.income_money.amount - previous_totals.expense_money.amount),
        income_change: change_stats(previous_totals.income_money.amount, current_totals.income_money.amount),
        expenses_change: change_stats(previous_totals.expense_money.amount, current_totals.expense_money.amount)
      }
      comparison[:expense_category_changes] = category_changes(previous, period) unless account_ids
      add_earlier_period_coverage(comparison, previous, period, account_ids)
      comparison
    end

    # When the earlier period starts before the first transaction, its totals are
    # low because data is missing. Compare only the dates with data on both sides,
    # and put that first so the model leads with it.
    def add_earlier_period_coverage(comparison, previous, period, account_ids)
      start = data_start_date
      comparison[:data_start_date] = start
      return unless start.present? && previous.start_date < start && start <= previous.end_date

      covered_days = (previous.end_date - start).to_i + 1
      earlier = Period.custom(start_date: start, end_date: previous.end_date)
      current = Period.custom(start_date: same_point_in(period, previous, start), end_date: period.end_date)
      earlier_totals = income_statement.totals_for(earlier, account_ids: account_ids)
      current_totals = income_statement.totals_for(current, account_ids: account_ids)

      note = "The earlier period (#{previous.start_date} to #{previous.end_date}) has data for #{covered_days} of #{previous.days} days: "              "no transactions before #{start}. Lead with covered_dates_comparison, which compares only the dates that have data in both periods."
      covered = {
        earlier: { start_date: earlier.start_date, end_date: earlier.end_date,
                   income: format_money(earlier_totals.income_money.amount), expenses: format_money(earlier_totals.expense_money.amount) },
        current: { start_date: current.start_date, end_date: current.end_date,
                   income: format_money(current_totals.income_money.amount), expenses: format_money(current_totals.expense_money.amount) },
        income_change: change_stats(earlier_totals.income_money.amount, current_totals.income_money.amount),
        expenses_change: change_stats(earlier_totals.expense_money.amount, current_totals.expense_money.amount)
      }
      # One set of category changes, over the covered dates, so the lines add up to the total change.
      unless account_ids
        covered[:expense_category_changes] = category_changes(earlier, current)
        comparison[:expense_category_changes] = covered[:expense_category_changes]
      end
      # The main figures are the covered ones; the model quoted the unmatched full-period
      # totals first while they were the main keys.
      full_current = income_statement.totals_for(period, account_ids: account_ids)
      comparison[:unmatched_full_period] = comparison.slice(:start_date, :end_date, :income, :expenses, :net, :income_change, :expenses_change)
        .merge(current_income: format_money(full_current.income_money.amount), current_expenses: format_money(full_current.expense_money.amount),
               note: "Do not quote: the earlier period has no data before #{start}, so these totals are not comparable.")
      comparison.merge!(
        start_date: earlier.start_date, end_date: earlier.end_date,
        income: covered[:earlier][:income], expenses: covered[:earlier][:expenses],
        net: format_money(earlier_totals.income_money.amount - earlier_totals.expense_money.amount),
        current_start_date: current.start_date, current_income: covered[:current][:income], current_expenses: covered[:current][:expenses],
        income_change: covered[:income_change], expenses_change: covered[:expenses_change]
      )
      comparison.replace({ data_note: note, covered_dates_comparison: covered }.merge(comparison))
    end

    # The date in the current period that matches `date` in the earlier one: by
    # calendar months when both start on the same day of the month (last year,
    # whole months), else by days.
    def same_point_in(period, previous, date)
      if period.start_date.day == previous.start_date.day
        months = (period.start_date.year * 12 + period.start_date.month) - (previous.start_date.year * 12 + previous.start_date.month)
        date >> months
      else
        date + (period.start_date - previous.start_date).to_i.days
      end
    end

    # Whole calendar months compare with the same number of months before;
    # any other range with the equal-length window before it.
    def previous_period_for(period)
      start_date, end_date = period.start_date, period.end_date
      if start_date == start_date.beginning_of_month && end_date == end_date.end_of_month
        months = (end_date.year * 12 + end_date.month) - (start_date.year * 12 + start_date.month) + 1
        Period.custom(start_date: start_date << months, end_date: start_date - 1.day)
      else
        Period.custom(start_date: start_date - period.days.days, end_date: start_date - 1.day)
      end
    end

    def category_changes(previous, current)
      changes_between(top_level_expense_categories(previous), top_level_expense_categories(current))
    end

    def changes_between(before, after)
      (before.keys | after.keys).filter_map do |name|
        old_total = before.fetch(name, 0)
        new_total = after.fetch(name, 0)
        change = new_total - old_total
        next if change.zero?

        { name: name, previous: format_money(old_total), current: format_money(new_total), change: format_money(change), abs: change.abs }
      end.sort_by { |row| -row[:abs] }.map { |row| row.except(:abs) }
    end

    def change_stats(previous_amount, current_amount)
      delta = current_amount - previous_amount
      percent = previous_amount.zero? ? nil : ((delta / previous_amount.to_f) * 100).round(1)

      {
        amount: format_money(delta),
        percent: percent
      }
    end

    def format_money(value)
      Money.new(value, family.currency).format
    end

    def calculate_savings_rate(total_income, total_expenses)
      return 0 if total_income.zero?
      savings = total_income - total_expenses
      rate = (savings / total_income.to_f) * 100
      rate.round(2)
    end

    def to_ai_category_totals(category_totals)
      hierarchical_groups = category_totals.group_by { |ct| ct.category.parent_id }.then do |grouped|
        root_category_totals = grouped[nil] || []

        root_category_totals.each_with_object({}) do |ct, hash|
          subcategory_totals = ct.category.name == "Uncategorized" ? [] : (grouped[ct.category.id] || [])
          hash[ct.category.name] = {
            category_total: ct,
            subcategory_totals: subcategory_totals
          }
        end
      end

      hierarchical_groups.sort_by { |name, data| -data.dig(:category_total).total }.map do |name, data|
        {
          name: name,
          total: format_money(data.dig(:category_total).total),
          percentage_of_total: number_to_percentage(data.dig(:category_total).weight, precision: 1),
          subcategory_totals: data.dig(:subcategory_totals).map do |st|
            {
              name: st.category.name,
              total: format_money(st.total),
              percentage_of_total: number_to_percentage(st.weight, precision: 1)
            }
          end
        }
      end
    end

    def get_insights(income_data, expense_data)
      net_income = income_data.total - expense_data.total
      savings_rate = calculate_savings_rate(income_data.total, expense_data.total)

      {
        net_income: format_money(net_income),
        savings_rate: number_to_percentage(savings_rate)
      }
    end

    TYPICAL_MONTHS = 12

    # A normal month: the last 12 full calendar months before this one, from
    # the first full month of data. The all-history family stats mixed part
    # months and different windows for income and spending.
    # One line per top-level spending category: its mean over the window (months
    # with no spend count as zero). Categories that net to a refund are not lines.
    # The full calendar months behind a normal month: the last 12 before this one,
    # from the first full month of data. Returns [months, window_start, window_end]
    # or a hash to return when there is no full month.
    def typical_window
      window_end = Date.current.beginning_of_month - 1.day
      start = data_start_date
      return { full_months: 0 } if start.nil?

      first_full = start == start.beginning_of_month ? start : start.next_month.beginning_of_month
      window_start = [ first_full, (window_end.beginning_of_month << (TYPICAL_MONTHS - 1)) ].max
      return { full_months: 0, data_start_date: start } if window_start > window_end

      months = []
      cursor = window_start
      while cursor <= window_end
        months << bucket_raw(Period.custom(start_date: cursor, end_date: cursor.end_of_month), nil)
        cursor = cursor.next_month
      end
      [ months, window_start, window_end ]
    end

    # For a figure that is only a mean (typical expenses, a budget line).
    def window_label(months, window_start, window_end)
      "mean of #{months_label(months, window_start, window_end)}"
    end

    # For a block with both mean_ and median_ figures: the months only, so a
    # median is not quoted as "mean of ...".
    def months_label(months, window_start, window_end)
      "the #{months.size} full months #{window_start.strftime('%b %Y')} to #{window_end.strftime('%b %Y')}"
    end

    def typical_month
      window = typical_window
      return window if window.is_a?(Hash)

      months, window_start, window_end = window
      incomes = months.map { |m| m[:income] }
      expenses = months.map { |m| m[:expenses] }
      count = months.size.to_d
      mean_income = (incomes.sum / count).round(2)

      {
        label: months_label(months, window_start, window_end),
        window_start: window_start,
        window_end: window_end,
        full_months: months.size,
        mean_income: format_money(mean_income),
        median_income: format_money(median(incomes)),
        mean_expenses: format_money((expenses.sum / count).round(2)),
        median_expenses: format_money(median(expenses)),
        mean_net: format_money(mean_income - (expenses.sum / count).round(2))
      }
    end

  public

    # Used by get_balance_sheet for "months of spending the cash covers": the
    # same window and rule as typical_month. nil when there is no full month.
    def typical_expenses
      window = typical_window
      return nil if window.is_a?(Hash)

      months, window_start, window_end = window
      { amount: (months.sum { |m| m[:expenses] } / months.size.to_d).round(2), label: window_label(months, window_start, window_end) }
    end

    # Used by suggest_monthly_budget: the model picked its own window for a
    # budget when the lines sat inside a result with a date range.
    def budget_suggestion
      window = typical_window
      return window.merge(next_step: BUDGET_NEXT_STEP) if window.is_a?(Hash)

      months, window_start, window_end = window
      money_in = months.map { |m| income_by_top_level_category(m[:period]) }
      uncategorized = Category.uncategorized_name
      lines = budget_lines(months, money_in, skip: uncategorized)
      total = lines.sum { |row| row[:value] }
      mean_income = (months.sum { |m| m[:income] } / months.size.to_d).round(2)
      existing = existing_budget
      lines.each { |row| row[:budgeted_now] = format_money(existing[:lines].fetch(row[:category], 0)) } if existing
      uncat_mean = (months.sum { |m| m[:categories].fetch(uncategorized, 0) } / months.size.to_d).round(2)

      result = { label: window_label(months, window_start, window_end) }
      result[:existing_budget] = existing.except(:lines) if existing
      result[:lines] = lines.map { |row| row.except(:value) }
      result[:total] = format_money(total)
      result[:how] = "Each line is its spending less refunds into the same category, so the total is lower than the report's expenses; refunds_taken_off shows the amount a month."
      result[:mean_income] = format_money(mean_income)
      result[:left_after_budget] = format_money(mean_income - total)
      if uncat_mean.positive?
        result[:uncategorized] = { monthly: format_money(uncat_mean),
                                   note: "Spending with no category, not in the total. The user categorises it to budget it." }
      end
      result[:next_step] = BUDGET_NEXT_STEP
      result
    end

  private

    BUDGET_NEXT_STEP = "Show this suggestion and its label only. Do not offer to set, apply or create a budget; the user changes budgets in Sure."

    def income_by_top_level_category(period)
      income_statement.income_totals(period: period).category_totals
        .reject { |ct| ct.total.zero? || ct.category.subcategory? }
        .to_h { |ct| [ ct.category.name, ct.total ] }
    end

    # One line per top-level spending category: its mean net spend over the window
    # (money back into the same category is taken off, so a pay-back category nets
    # to zero; months with no spend count as zero). Non-positive means are not lines.
    def budget_lines(months, money_in, skip:)
      names = months.flat_map { |m| m[:categories].keys }.uniq - [ skip ]
      names.filter_map do |name|
        spent = months.map { |m| m[:categories].fetch(name, 0) }
        net = spent.zip(money_in).map { |out, ins| out - ins.fetch(name, 0) }
        mean = (net.sum / months.size.to_d).round(2)
        next unless mean.positive?

        refunds = (money_in.sum { |ins| ins.fetch(name, 0) } / months.size.to_d).round(2)
        row = { category: name, monthly_budget: format_money(mean), months_with_spend: spent.count(&:positive?),
                of_months: months.size, value: mean,
                basis: "total over #{months.size} months divided by #{months.size} (spent in #{spent.count(&:positive?)} of them)" }
        row[:refunds_taken_off] = format_money(refunds) if refunds.positive?
        row
      end.sort_by { |row| -row[:value] }
    end

    # The model offered to "set these as your budget" when one already existed.
    def existing_budget
      month = Date.current.beginning_of_month
      budget = family.budgets.where(start_date: month).where.not(budgeted_spending: nil)
        .includes(budget_categories: :category).detect { |b| b.viewable_by?(user) }
      return nil unless budget

      lines = budget.budget_categories.each_with_object({}) do |bc, acc|
        acc[bc.category.name] = bc.budgeted_spending.to_d if bc.category
      end
      { month: month.strftime("%b %Y"), budgeted_spending: format_money(budget.budgeted_spending),
        note: "The user already has a budget for this month. Compare the suggestion with it (budgeted_now on each line).",
        lines: lines }
    end
end
