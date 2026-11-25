require "test_helper"

class Assistant::Function::SuggestMonthlyBudgetTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @fn = Assistant::Function::SuggestMonthlyBudget.new(@user)
    @first_full = Date.current.beginning_of_month - 2.months
    @user.family.budgets.delete_all
  end

  def add(date, amount, category, name: "Synthetic row")
    accounts(:depository).entries.create!(name: name, date: date, amount: amount, currency: "USD",
                                          entryable: Transaction.new(category: category))
  end

  def create_two_full_months
    add(@first_full, 300, categories(:food_and_drink))
    add(@first_full + 1.month + 4.days, 100, categories(:food_and_drink))
    add(@first_full + 1.month + 6.days, 50, categories(:one))
    add(@first_full + 10.days, -1000, categories(:income))
    add(@first_full + 1.month + 10.days, -1000, categories(:income))
  end

  test "has a name that is not get_budget and takes no dates" do
    assert_equal "suggest_monthly_budget", @fn.name
    assert_empty @fn.params_schema[:properties]
  end

  test "gives one line per spending category over the typical-month window, with its total" do
    create_two_full_months

    result = @fn.call

    assert_equal "mean of the 2 full months #{@first_full.strftime('%b %Y')} to #{(@first_full + 1.month).strftime('%b %Y')}", result[:label]
    assert_equal [
      { category: "Food & Drink", monthly_budget: "$200.00", months_with_spend: 2, of_months: 2,
        basis: "total over 2 months divided by 2 (spent in 2 of them)" },
      { category: "Test", monthly_budget: "$25.00", months_with_spend: 1, of_months: 2,
        basis: "total over 2 months divided by 2 (spent in 1 of them)" }
    ], result[:lines]
    assert_equal "$225.00", result[:total]
    assert_equal "$1,000.00", result[:mean_income]
    assert_equal "$775.00", result[:left_after_budget]
  end

  test "a category with only refunds is not a line" do
    create_two_full_months
    add(@first_full + 12.days, -40, categories(:subcategory))

    names = @fn.call[:lines].map { |row| row[:category] }

    assert_not_includes names, "Restaurants"
    assert_not_includes names, "Income"
  end

  test "a pay-back category whose money comes back is not a line" do
    create_two_full_months
    payback = @user.family.categories.create!(name: "Synthetic pay-backs", color: "#6172F3", lucide_icon: "shapes")
    [ @first_full, @first_full + 1.month ].each do |month|
      add(month + 2.days, 120, payback)
      add(month + 9.days, -120, payback)
    end

    assert_not_includes @fn.call[:lines].map { |row| row[:category] }, "Synthetic pay-backs"
  end

  test "uncategorised spending is not a line and is named apart" do
    create_two_full_months
    add(@first_full + 3.days, 60, nil)

    result = @fn.call

    assert_not_includes result[:lines].map { |row| row[:category] }, Category.uncategorized_name
    assert_equal "$30.00", result[:uncategorized][:monthly]
    assert_includes result[:uncategorized][:note], "not in the total"
  end

  test "names the budget the user already has, before the lines, with budgeted_now per line" do
    create_two_full_months
    budget = Budget.find_or_bootstrap(@user.family, start_date: Date.current.beginning_of_month, user: @user)
    budget.update_columns(budgeted_spending: 400)
    budget.budget_categories.find_by!(category: categories(:food_and_drink)).update_columns(budgeted_spending: 180)

    result = @fn.call
    line = result[:lines].find { |row| row[:category] == "Food & Drink" }

    assert_equal Date.current.strftime("%b %Y"), result[:existing_budget][:month]
    assert_equal "$400.00", result[:existing_budget][:budgeted_spending]
    assert_operator result.keys.index(:existing_budget), :<, result.keys.index(:lines)
    assert_equal "$180.00", line[:budgeted_now]
  end

  test "has no existing budget when the user has none" do
    create_two_full_months

    assert_not @fn.call.key?(:existing_budget)
  end

  test "ends with a next step that does not offer to set the budget" do
    create_two_full_months

    result = @fn.call

    assert_equal :next_step, result.keys.last
    assert_includes result[:next_step], "Do not offer to set, apply or create"
  end

  test "is in the assistant's tool list and the description sends budget suggestions here" do
    assert_includes Assistant.function_classes, Assistant::Function::SuggestMonthlyBudget
    assert_includes Assistant::Function::SuggestMonthlyBudget.description, "based on their real spending"
  end

  test "a line with refunds says how much a month they take off" do
    create_two_full_months
    add(@first_full + 20.days, -30, categories(:food_and_drink))

    line = @fn.call[:lines].find { |row| row[:category] == "Food & Drink" }

    assert_equal "$185.00", line[:monthly_budget]
    assert_equal "$15.00", line[:refunds_taken_off]
    assert_includes @fn.call[:how], "refunds"
  end
end
