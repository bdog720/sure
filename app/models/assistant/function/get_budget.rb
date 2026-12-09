class Assistant::Function::GetBudget < Assistant::Function
  include ActiveSupport::NumberHelper
  include Assistant::Function::MonthResolvable

  MAX_PRIOR_MONTHS = 11
  NOT_SPENT_YET = "nothing spent yet this month; it may not be due yet".freeze

  class << self
    def name
      "get_budget"
    end

    def description
      <<~INSTRUCTIONS
        Use this to see how the user is tracking against their monthly budget — total
        budgeted vs spent and a parent/subcategory breakdown matching the budget UI.

        This is great for answering questions like:
        - How am I tracking against my budget this month?
        - Which categories am I over budget on?
        - How does this month's spending compare to the last few months?

        Parameters:
        - `month` (optional): "YYYY-MM" or "MMM-YYYY". Defaults to the current month.
        - `prior_months` (optional): integer 0..#{MAX_PRIOR_MONTHS}. Number of months
          preceding the target month to include for trend comparison. Default 0.

        Each month has a label. A month with no budget, or with a budget that has
        no amounts, has budget: "none: ..." and no figures: say so for that month.
        over_budget and under_half list the categories of each month (Uncategorized
        included); months_over_budget counts in how many months each category went
        over. Quote these lists; do not work them out yourself. In the current
        month, a budgeted line with nothing spent so far has percent_spent
        "0.0%: nothing spent yet this month; it may not be due yet" (quote it
        as it is), is in under_half with "(nothing spent yet)" after its name, and is
        named in not_spent_yet, one sentence to quote word for word. For "which
        lines used less than half", quote each month's under_half_in_words
        sentence word for word: it keeps the lines with nothing spent yet.

        Example (current month only):

        ```
        get_budget({})
        ```

        Example (current month plus last 2 months):

        ```
        get_budget({ month: "#{Date.current.strftime('%Y-%m')}", prior_months: 2 })
        ```
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      properties: {
        month: {
          type: "string",
          description: "Target month in YYYY-MM or MMM-YYYY format. Always pass it; for this month, use the month of today's date."
        },
        prior_months: {
          type: "integer",
          description: "Number of months before the target month to also return for trend comparison.",
          minimum: 0,
          maximum: MAX_PRIOR_MONTHS
        }
      },
      # Required: a call with no arguments is the form the Ollama gemma4
      # parser drops (see get_budget_test).
      required: [ "month" ]
    )
  end

  # A month with no budget was dropped and only counted; the model then named a
  # month that was never asked for (the next one) to fill the gap.
  NO_BUDGET = "none: no budget was set for this month".freeze
  # Opening a month in Sure creates an empty budget; the model read it as a budget.
  NO_BUDGET_AMOUNTS = "none: the budget for this month was opened in Sure but has no amounts set".freeze

  def call(params = {})
    target_start = resolve_month_start(params["month"])
    prior = [ params["prior_months"].to_i, 0 ].max
    prior = [ prior, MAX_PRIOR_MONTHS ].min

    month_starts = (0..prior).map { |offset| shift_months(target_start, -offset) }.reverse

    months = month_starts.map do |start_date|
      # Only an existing current-month budget is bootstrapped; a read must not
      # create a budget record for any month.
      payload = (build_month_payload(start_date, bootstrap: start_date == target_start && start_date == resolve_month_start(nil)) if Budget.budget_date_valid?(start_date, family: family))
      payload || { month: Budget.date_to_param(start_date), label: month_label(start_date), budget: NO_BUDGET }
    end

    {
      currency: family.currency,
      months: months,
      months_over_budget: months_over_budget(months)
    }
  end

  private
    def build_month_payload(start_date, bootstrap:)
      budget_start, budget_end = Budget.period_for(start_date, family: family)
      budget = family.budgets.find_by(
        start_date: budget_start,
        end_date: budget_end,
        user: family.personal_budgets? ? user : nil
      )
      return nil unless budget

      # An existing current budget is brought up to date (categories, rollover)
      # as the budget page does. A question never creates a budget record: an
      # empty one made the month look set up in Sure.
      budget = Budget.find_or_bootstrap(family, start_date: start_date, user: user) if bootstrap
      return { month: budget.to_param, label: month_label(budget.start_date), budget: NO_BUDGET_AMOUNTS } unless budget.initialized?

      groups = BudgetCategory::Group.for(budget.budget_categories)
      categories = groups.map { |group| serialize_group(group, include_daily_suggestion: budget.current?) }
      uncategorized = budget.uncategorized_budget_category
      # As the budget page: over (or spending with no budget), or on track with
      # the money not given to any line. With spending as the only test, an
      # answer said the budget had no Uncategorized line.
      if uncategorized.any_over_budget? || uncategorized.on_track?
        categories << serialize_category(uncategorized, include_daily_suggestion: false).merge(color: uncategorized.category.color, subcategories: [])
      end
      lines = categories.flat_map { |c| [ c ] + c[:subcategories].reject { |sub| sub[:inherits_parent_budget] } }

      # Bills not yet due this month showed as under half with no note, and the
      # answer left this list out while it came after all the figures.
      # Uncategorized holds no bills: its amount is what no line was given.
      not_spent_names = budget.current? ? lines.select { |c| c[:budgeted_amount].positive? && c[:actual_amount].zero? && c[:name] != Category.uncategorized_name }.map { |c| c[:name] } : []
      under_half_lines = lines.select { |c| c[:budgeted_amount].positive? && c[:actual_amount] < c[:budgeted_amount] / 2 }
      {
        month: budget.to_param,
        label: month_label(budget.start_date),
        not_spent_yet: not_spent_sentence(not_spent_names),
        under_half_in_words: under_half_sentence(month_label(budget.start_date), under_half_lines, not_spent_names),
        period: {
          start_date: budget.start_date,
          end_date: budget.end_date
        },
        is_current: budget.current?,
        initialized: budget.initialized?,
        totals: {
          budgeted_spending: format_money(budget.budgeted_spending),
          allocated_spending: format_money(budget.allocated_spending),
          available_to_allocate: format_money(budget.available_to_allocate),
          actual_spending: format_money(budget.actual_spending),
          available_to_spend: format_money(budget.available_to_spend),
          percent_of_budget_spent: format_percent(budget.initialized? ? budget.percent_of_budget_spent : 0),
          overage_percent: format_percent(budget.overage_percent)
        },
        income: income_payload(budget),
        # As the budget page: over its budget, or spending with no budget.
        over_budget: lines.select { |c| %w[over_budget unbudgeted].include?(c[:status]) }.map { |c| c[:name] },
        # Leaving the 0-spent lines out gave "no categories used less than half".
        under_half: under_half_lines.map { |c| not_spent_names.include?(c[:name]) ? "#{c[:name]} (nothing spent yet)" : c[:name] },
        categories: categories.map { |c| strip_amounts(c) }
      }.compact
    end

    def strip_amounts(category)
      category.except(:budgeted_amount, :actual_amount).tap do |c|
        c[:subcategories] = c[:subcategories].map { |sub| sub.except(:budgeted_amount, :actual_amount) } if c[:subcategories]
      end
    end

    def months_over_budget(months)
      months.flat_map { |m| Array(m[:over_budget]) }.tally.sort_by { |name, count| [ -count, name ] }.to_h
    end

    def month_label(start_date)
      family.uses_custom_month_start? ? "#{start_date.strftime('%-d %b %Y')} to #{(shift_months(start_date, 1) - 1).strftime('%-d %b %Y')}" : start_date.strftime("%b %Y")
    end


    def serialize_group(group, include_daily_suggestion:)
      parent = group.budget_category
      serialize_category(parent, include_daily_suggestion: include_daily_suggestion).merge(
        color: parent.category.color,
        subcategories: group.budget_subcategories.map do |sub|
          serialize_category(sub, include_daily_suggestion: include_daily_suggestion).merge(
            inherits_parent_budget: sub.inherits_parent_budget?
          )
        end
      )
    end

    # include_daily_suggestion is true for the current month only.
    # One sentence, not a list: given a list, the model wrote its own heading
    # and dropped "it may not be due yet".
    # Income above the plan gave "remaining expected income of -$X" in an answer.
    def income_payload(budget)
      remaining = (budget.expected_income || 0).to_d - budget.actual_income.to_d
      {
        expected_income: format_money(budget.expected_income),
        actual_income: format_money(budget.actual_income),
        remaining_expected_income: format_money([ remaining, 0 ].max),
        income_above_expected: (format_money(-remaining) if remaining.negative?)
      }.compact
    end

    def not_spent_sentence(names)
      return if names.empty?

      "Nothing spent yet this month on #{and_list(names)} (it may not be due yet)."
    end

    # 9 Dec retest of 0.7.7-hl-1: given the under_half list, the answers to
    # "which lines used less than half" dropped the lines with nothing spent
    # yet, or put them in a side note. One sentence per month to quote. With
    # those lines in a clause of their own, 4 of 8 synthetic answers still
    # dropped them; inside the one list, with a count, 6 of 8 kept them all.
    def under_half_sentence(label, lines, not_spent_names)
      return "No budget line used less than half of its budget in #{label}." if lines.empty?

      items = lines.map { |c| not_spent_names.include?(c[:name]) ? "#{c[:name]} (0.0%, nothing spent yet)" : "#{c[:name]} (#{c[:percent_spent]})" }
      text = "#{items.size} #{'line'.pluralize(items.size)} used less than half of the budget in #{label}: #{and_list(items)}."
      text += " A line with nothing spent yet counts here; it may not be due yet." if lines.any? { |c| not_spent_names.include?(c[:name]) }
      text
    end

    def and_list(items)
      items.to_sentence(last_word_connector: " and ", two_words_connector: " and ")
    end

    def serialize_category(bc, include_daily_suggestion:)
      budgeted = (bc.display_budgeted_spending || 0).to_d
      actual = (bc.actual_spending || 0).to_d
      percent = format_percent(bc.percent_of_budget_spent || 0)
      # The answer quoted "0.0% spent" for a bill not due yet: the note was in a separate list.
      percent += ": #{NOT_SPENT_YET}" if include_daily_suggestion && budgeted.positive? && actual.zero?
      payload = {
        name: bc.name,
        budgeted: format_money(bc.display_budgeted_spending),
        actual: format_money(bc.actual_spending),
        budgeted_amount: budgeted,
        actual_amount: actual,
        available: format_money(bc.available_to_spend),
        percent_spent: percent,
        status: category_status(bc)
      }

      if include_daily_suggestion
        suggestion = bc.suggested_daily_spending
        payload[:suggested_daily_spending] = suggestion[:amount].format if suggestion
      end

      payload
    end

    def category_status(bc)
      return "over_budget" if bc.over_budget_with_budget?
      return "unbudgeted" if bc.unbudgeted_with_spending?
      return "near_limit" if bc.budgeted? && bc.near_limit?
      return "on_track" if bc.on_track?
      "no_activity"
    end

    def shift_months(date, n)
      shifted = date >> n
      if family.uses_custom_month_start?
        family.custom_month_start_for(shifted)
      else
        shifted.beginning_of_month
      end
    end

    def format_money(value)
      Money.new(value || 0, family.currency).format
    end

    def format_percent(value)
      number_to_percentage(value || 0, precision: 1)
    end
end
