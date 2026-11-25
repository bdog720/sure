# SuggestMonthlyBudget — a read-only budget suggestion with no date range.
# Asked for a budget "based on our real spending", local models asked the
# income statement for all history and quoted means over a window of their own
# choice; this tool always uses the typical-month window.
class Assistant::Function::SuggestMonthlyBudget < Assistant::Function
  class << self
    def name
      "suggest_monthly_budget"
    end

    def description
      <<~INSTRUCTIONS
        Use this when the user asks for a suggested or sensible monthly budget,
        a budget per category, or a budget based on their real spending.
        It takes no dates: it always uses the last 12 full months.

        Returns label (the window), one line per spending category
        (monthly_budget, months_with_spend of of_months, basis), total,
        mean_income and left_after_budget. existing_budget, when present, is
        the budget the user already has for this month; each line then has
        budgeted_now. uncategorized is spending with no category (not a line).

        Quote the lines, the total and the label. Do not add the lines up.
        It is read-only: to see how the user tracks against a budget, use
        get_budget instead.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(properties: {})
  end

  def call(_params = {})
    Assistant::Function::GetIncomeStatement.new(user).budget_suggestion
  end
end
