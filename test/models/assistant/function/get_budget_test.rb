require "test_helper"

class Assistant::Function::GetBudgetTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @family = @user.family
    @function = Assistant::Function::GetBudget.new(@user)
  end

  def past_budget(start)
    Budget.find_or_bootstrap(@family, start_date: start, user: @user).tap { |b| b.update_columns(budgeted_spending: 500) }
  end

  test "has correct name" do
    assert_equal "get_budget", @function.name
  end

  test "has a description" do
    assert_not_empty @function.description
  end

  test "is not in strict mode" do
    refute @function.strict_mode?
  end

  # Gemma 4 on Ollama sometimes writes a call with no arguments as
  # call:get_budget({}); the Ollama gemma4 parser drops it and the turn comes
  # back empty (10 to 13 of 20 replays). With month required: 1 of 20.
  test "params_schema requires month and keeps prior_months optional" do
    schema = @function.params_schema
    assert schema[:properties].key?(:prior_months)
    assert_equal [ "month" ], schema[:required]
    assert_includes schema[:properties][:month][:description], "Always pass it"
  end

  test "returns current month when no month given" do
    past_budget(Date.current.beginning_of_month)
    result = @function.call({})

    assert_equal @family.currency, result[:currency]
    assert_equal 1, result[:months].length

    month = result[:months].first
    assert month[:is_current]
    assert_equal Date.current.beginning_of_month, month[:period][:start_date]
    assert_equal Date.current.end_of_month, month[:period][:end_date]
  end

  test "returns N+1 months sorted oldest first when prior_months is set" do
    current_start = Date.current.beginning_of_month
    2.times do |i|
      prior_start = current_start << (i + 1)
      Budget.create!(
        family: @family,
        start_date: prior_start,
        end_date: prior_start.end_of_month,
        currency: @family.currency,
        budgeted_spending: 500
      )
    end

    result = @function.call("prior_months" => 2)

    assert_equal 3, result[:months].length
    starts = result[:months].map { |m| m[:period][:start_date] }
    assert_equal starts.sort, starts
    assert_equal current_start, starts.last
  end

  test "does not bootstrap budgets for prior_months that do not exist" do
    initial_count = Budget.count

    result = @function.call("prior_months" => 3)

    assert_equal initial_count, Budget.count, "no prior budgets should be created as a side effect"
    assert_equal 4, result[:months].length
    assert_equal 3, result[:months].count { |m| m[:budget].to_s.start_with?("none") }
    assert_not result.key?(:months_unavailable)
  end

  test "clamps prior_months above MAX_PRIOR_MONTHS" do
    result = @function.call("prior_months" => 99)
    assert_operator result[:months].length, :<=, Assistant::Function::GetBudget::MAX_PRIOR_MONTHS + 1
  end

  test "accepts YYYY-MM month format" do
    target = Date.current.beginning_of_month << 1
    past_budget(target)
    result = @function.call("month" => target.strftime("%Y-%m"))

    assert_equal 1, result[:months].length
    assert_equal target, result[:months].first[:period][:start_date]
  end

  test "accepts MMM-YYYY month format" do
    target = Date.current.beginning_of_month << 1
    past_budget(target)
    result = @function.call("month" => target.strftime("%b-%Y").downcase)

    assert_equal target, result[:months].first[:period][:start_date]
  end

  test "respects custom month_start_day so slug input roundtrips" do
    @family.update!(month_start_day: 15)
    target = Date.new(Date.current.year, Date.current.month, 15) - 2.months
    slug = target.strftime("%b-%Y").downcase
    past_budget(target)

    result = @function.call("month" => slug)

    assert_equal 1, result[:months].length
    month = result[:months].first
    assert_equal slug, month[:month]
    assert_equal target, month[:period][:start_date]
  end

  test "does not leak another family member's personal budget in trend months" do
    @family.update!(personal_budgets: true)
    prior_start = Date.current.beginning_of_month << 1

    other_budget = Budget.find_or_bootstrap(@family, start_date: prior_start, user: users(:family_member))
    other_bc = other_budget.budget_categories.find { |bc| bc.category == categories(:food_and_drink) }
    other_bc.update!(budgeted_spending: 12345)

    result = @function.call("prior_months" => 1)

    assert_equal 2, result[:months].length
    assert result[:months].first[:budget].to_s.start_with?("none"), "another member's personal budget must not surface as a trend month"
  end

  test "raises on invalid month format" do
    assert_raises(Assistant::Error) do
      @function.call("month" => "not-a-month")
    end
  end

  test "rejects month strings with trailing characters" do
    [ "2026-05-01", "2026-05foo", "may-2026foo" ].each do |raw|
      assert_raises(Assistant::Error, "Expected #{raw.inspect} to be rejected") do
        @function.call("month" => raw)
      end
    end
  end

  test "nests subcategories under their parent" do
    result = @function.call({})
    categories = result[:months].first[:categories]

    food = categories.find { |c| c[:name] == "Food & Drink" }
    assert food, "Food & Drink parent should be present"
    sub_names = food[:subcategories].map { |s| s[:name] }
    assert_includes sub_names, "Restaurants"
  end

  test "category status reflects over_budget helper" do
    budget = Budget.find_or_bootstrap(@family, start_date: Date.current.beginning_of_month, user: @user)
    food_bc = budget.budget_categories.find { |bc| bc.category == categories(:food_and_drink) }
    food_bc.update!(budgeted_spending: 100)

    BudgetCategory.any_instance.stubs(:actual_spending).returns(150)

    result = @function.call({})
    food = result[:months].first[:categories].find { |c| c[:name] == "Food & Drink" }
    assert_equal "over_budget", food[:status]
  end

  test "category status is near_limit when spending outside bills fills the line" do
    assert_equal "near_limit", food_status(spent: 95, bills_paid: 0)
  end

  # Bills paid early fill the line without using anything up.
  test "category status is on_track when bills fill the line" do
    assert_equal "on_track", food_status(spent: 95, bills_paid: 95)
  end

  test "suggested_daily_spending omitted on non-current months" do
    target = Date.current.beginning_of_month << 1
    past_budget(target)
    result = @function.call("month" => target.strftime("%Y-%m"))
    past = result[:months].first

    refute past[:is_current]
    past[:categories].each do |cat|
      refute cat.key?(:suggested_daily_spending), "Past months should not include suggested_daily_spending"
      cat[:subcategories].each do |sub|
        refute sub.key?(:suggested_daily_spending), "Past month subcategories should not include suggested_daily_spending"
      end
    end
  end

  test "includes color on parent categories" do
    result = @function.call({})
    result[:months].first[:categories].each do |cat|
      assert cat.key?(:color), "Each parent category should expose a color"
    end
  end

  test "totals expose budget pacing fields" do
    result = @function.call({})
    totals = result[:months].first[:totals]

    %i[budgeted_spending allocated_spending available_to_allocate actual_spending
       available_to_spend percent_of_budget_spent overage_percent].each do |key|
      assert totals.key?(key), "totals should include #{key}"
    end
  end

  test "a prior month with no budget is named in its place, between the months that have one" do
    current_start = Date.current.beginning_of_month
    first = current_start << 2
    Budget.create!(family: @family, start_date: first, end_date: first.end_of_month, currency: @family.currency)

    months = @function.call("prior_months" => 2)[:months]

    assert_equal [ first, current_start << 1, current_start ].map { |d| d.strftime("%b %Y") }, months.map { |m| m[:label] }
    assert_equal Assistant::Function::GetBudget::NO_BUDGET, months.second[:budget]
    assert_not months.second.key?(:categories)
  end

  test "a future month with no budget is not created" do
    target = Date.current.beginning_of_month >> 1
    @family.budgets.where(start_date: target).destroy_all

    assert_no_difference "Budget.count" do
      month = @function.call("month" => target.strftime("%Y-%m"))[:months].first
      assert_equal Assistant::Function::GetBudget::NO_BUDGET, month[:budget]
    end
  end

  test "each month lists the categories over budget and under half of their budget" do
    budget = Budget.find_or_bootstrap(@family, start_date: Date.current.beginning_of_month, user: @user)
    budget.budget_categories.update_all(budgeted_spending: 0)
    food = budget.budget_categories.find { |bc| bc.category == categories(:food_and_drink) }
    food.update!(budgeted_spending: 100)
    other = budget.budget_categories.find { |bc| bc.category == categories(:one) }
    other.update!(budgeted_spending: 200)
    accounts(:depository).entries.create!(name: "Synthetic over row", date: Date.current.beginning_of_month, amount: 150,
                                          currency: "USD", entryable: Transaction.new(category: categories(:food_and_drink)))
    accounts(:depository).entries.create!(name: "Synthetic small row", date: Date.current.beginning_of_month, amount: 20,
                                          currency: "USD", entryable: Transaction.new(category: categories(:one)))

    month = @function.call({})[:months].first

    assert_includes month[:over_budget], "Food & Drink"
    assert_includes month[:under_half], categories(:one).name
    assert_not_includes month[:under_half], "Food & Drink"
  end

  test "in the current month, an under-half line with nothing spent is marked as maybe not due yet" do
    budget = Budget.find_or_bootstrap(@family, start_date: Date.current.beginning_of_month, user: @user)
    budget.budget_categories.update_all(budgeted_spending: 0)
    other = budget.budget_categories.find { |bc| bc.category == categories(:one) }
    other.update!(budgeted_spending: 200)
    accounts(:depository).entries.where(date: Date.current.beginning_of_month..).destroy_all

    month = @function.call({})[:months].first

    assert_equal "Nothing spent yet this month on #{categories(:one).name} (it may not be due yet).", month[:not_spent_yet]
  end

  # 28 Nov retest: given a list, the model wrote its own heading and lost
  # "it may not be due yet" in 3 of 3 answers. One sentence is quoted as it is.
  test "not_spent_yet is one sentence that names every line with nothing spent" do
    budget = Budget.find_or_bootstrap(@family, start_date: Date.current.beginning_of_month, user: @user)
    budget.budget_categories.update_all(budgeted_spending: 0)
    lines = budget.budget_categories.first(3)
    lines.each { |bc| bc.update!(budgeted_spending: 200) }
    accounts(:depository).entries.where(date: Date.current.beginning_of_month..).destroy_all
    names = lines.map { |bc| bc.category.name }

    sentence = @function.call({})[:months].first[:not_spent_yet]

    assert_match(/\ANothing spent yet this month on .+, .+ and .+ \(it may not be due yet\)\.\z/, sentence)
    names.each { |name| assert_includes sentence, name }
  end

  test "the current month has no not_spent_yet when every budgeted line has spending" do
    budget = Budget.find_or_bootstrap(@family, start_date: Date.current.beginning_of_month, user: @user)
    budget.budget_categories.update_all(budgeted_spending: 0)

    assert_not @function.call({})[:months].first.key?(:not_spent_yet)
  end

  # The retest of -17 answered "no categories used less than half" while one line was at 0%.
  test "in the current month, a line with nothing spent says so in its own percent_spent, and is under half with a note" do
    budget = Budget.find_or_bootstrap(@family, start_date: Date.current.beginning_of_month, user: @user)
    budget.budget_categories.update_all(budgeted_spending: 0)
    budget.budget_categories.find { |bc| bc.category == categories(:one) }.update!(budgeted_spending: 200)
    accounts(:depository).entries.where(date: Date.current.beginning_of_month..).destroy_all

    month = @function.call({})[:months].first
    line = month[:categories].flat_map { |c| [ c ] + c[:subcategories] }.find { |c| c[:name] == categories(:one).name }

    assert_equal "0.0%: nothing spent yet this month; it may not be due yet", line[:percent_spent]
    assert_includes month[:under_half], "#{categories(:one).name} (nothing spent yet)"
    assert_not_includes month[:under_half], categories(:one).name
  end

  # The retest of -17 quoted "remaining expected income of -$X" when income was above the plan.
  test "remaining_expected_income stops at $0 and the extra is income_above_expected" do
    budget = Budget.find_or_bootstrap(@family, start_date: Date.current.beginning_of_month, user: @user)
    budget.update_columns(expected_income: 1000)
    Budget.any_instance.stubs(:actual_income).returns(1250.to_d)

    income = @function.call({})[:months].first[:income]

    assert_equal "$0.00", income[:remaining_expected_income]
    assert_equal "$250.00", income[:income_above_expected]
  end

  test "below the expected income, there is no income_above_expected" do
    budget = Budget.find_or_bootstrap(@family, start_date: Date.current.beginning_of_month, user: @user)
    budget.update_columns(expected_income: 1000)
    Budget.any_instance.stubs(:actual_income).returns(400.to_d)

    income = @function.call({})[:months].first[:income]

    assert_equal "$600.00", income[:remaining_expected_income]
    assert_not income.key?(:income_above_expected)
  end

  # 9 Dec retest of 0.7.7-hl-1: for "which lines used less than half", the
  # answers left out the lines with nothing spent (0 of 4 synthetic runs listed them).
  test "under_half_in_words is one sentence with the under-half lines and the lines with nothing spent yet" do
    budget = Budget.find_or_bootstrap(@family, start_date: Date.current.beginning_of_month, user: @user)
    budget.budget_categories.update_all(budgeted_spending: 0)
    budget.budget_categories.find { |bc| bc.category == categories(:one) }.update!(budgeted_spending: 200)
    budget.budget_categories.find { |bc| bc.category == categories(:food_and_drink) }.update!(budgeted_spending: 100)
    budget.update_columns(budgeted_spending: budget.reload.allocated_spending)
    accounts(:depository).entries.where(date: Date.current.beginning_of_month..).destroy_all
    accounts(:depository).entries.create!(name: "Synthetic small row", date: Date.current.beginning_of_month, amount: 20,
                                          currency: "USD", entryable: Transaction.new(category: categories(:food_and_drink)))

    month = @function.call({})[:months].first

    sentence = month[:under_half_in_words]

    # Synthetic R2 on hl-2: with the nothing-spent lines in a separate clause,
    # 4 of 8 answers still dropped them; inside the one list, 6 of 8 kept them all.
    assert sentence.start_with?("2 lines used less than half of the budget in #{month[:label]}: "), sentence
    assert_includes sentence, "Food & Drink (20.0%)"
    assert_includes sentence, "#{categories(:one).name} (0.0%, nothing spent yet)"
    assert sentence.end_with?(". A line with nothing spent yet counts here; it may not be due yet."), sentence
  end

  test "in a past month, under_half_in_words gives each line with its percent and no not-due note" do
    target = Date.current.beginning_of_month << 1
    budget = past_budget(target)
    budget.budget_categories.update_all(budgeted_spending: 0)
    budget.budget_categories.find { |bc| bc.category == categories(:one) }.update!(budgeted_spending: 200)

    month = @function.call("month" => target.strftime("%Y-%m"))[:months].first

    assert_includes month[:under_half_in_words], "#{categories(:one).name} (0.0%)"
    assert_not_includes month[:under_half_in_words], "not be due"
  end

  test "under_half_in_words says so when no line used less than half" do
    budget = Budget.find_or_bootstrap(@family, start_date: Date.current.beginning_of_month, user: @user)
    budget.budget_categories.update_all(budgeted_spending: 0)
    budget.update_columns(budgeted_spending: 0)

    month = @function.call({})[:months].first

    assert_equal "No budget line used less than half of its budget in #{month[:label]}.", month[:under_half_in_words]
  end

  test "under_half_in_words comes right after not_spent_yet, before the figures" do
    budget = Budget.find_or_bootstrap(@family, start_date: Date.current.beginning_of_month, user: @user)
    budget.budget_categories.update_all(budgeted_spending: 0)
    budget.budget_categories.find { |bc| bc.category == categories(:one) }.update!(budgeted_spending: 200)
    accounts(:depository).entries.where(date: Date.current.beginning_of_month..).destroy_all

    keys = @function.call({})[:months].first.keys

    assert_equal [ :month, :label, :not_spent_yet, :under_half_in_words ], keys.first(4)
  end

  # 9 Dec retest: an answer said the budget had no Uncategorized line. The
  # budget page shows it (the money not given to any line) with nothing spent.
  test "the Uncategorized line is in categories when the budget page shows it, with nothing spent" do
    budget = Budget.find_or_bootstrap(@family, start_date: Date.current.beginning_of_month, user: @user)
    budget.budget_categories.update_all(budgeted_spending: 0)
    budget.budget_categories.find { |bc| bc.category == categories(:one) }.update!(budgeted_spending: 200)
    budget.update_columns(budgeted_spending: 500)
    accounts(:depository).entries.where(date: Date.current.beginning_of_month..).destroy_all
    uncategorized = Budget.find(budget.id).uncategorized_budget_category
    assert uncategorized.on_track?, "the budget page shows Uncategorized as on track"

    month = @function.call({})[:months].first
    line = month[:categories].find { |c| c[:name] == Category.uncategorized_name }

    assert line, "the Uncategorized line should be in categories"
    assert_not_includes line[:percent_spent], "not be due"
    assert_not_includes month[:not_spent_yet], Category.uncategorized_name
    assert_includes month[:under_half_in_words], "#{Category.uncategorized_name} (0.0%)"
  end

  test "the Uncategorized line is left out when the budget page leaves it out" do
    budget = Budget.find_or_bootstrap(@family, start_date: Date.current.beginning_of_month, user: @user)
    budget.budget_categories.update_all(budgeted_spending: 50)
    budget.update_columns(budgeted_spending: budget.reload.allocated_spending)
    accounts(:depository).entries.where(date: Date.current.beginning_of_month..).destroy_all

    names = @function.call({})[:months].first[:categories].map { |c| c[:name] }

    assert_not_includes names, Category.uncategorized_name
  end

  test "the description says a line with nothing spent is in under_half with a note" do
    assert_includes @function.description, "under_half with \"(nothing spent yet)\""
  end

  test "the description names under_half_in_words as the sentence to quote" do
    assert_includes @function.description, "under_half_in_words"
  end

  test "not_spent_yet comes right after the month label, before the figures" do
    budget = Budget.find_or_bootstrap(@family, start_date: Date.current.beginning_of_month, user: @user)
    budget.budget_categories.update_all(budgeted_spending: 0)
    budget.budget_categories.find { |bc| bc.category == categories(:one) }.update!(budgeted_spending: 200)
    accounts(:depository).entries.where(date: Date.current.beginning_of_month..).destroy_all

    keys = @function.call({})[:months].first.keys

    assert_equal [ :month, :label, :not_spent_yet ], keys.first(3)
  end

  test "in a past month, a line with nothing spent keeps a plain percent_spent" do
    target = Date.current.beginning_of_month << 1
    past_budget(target)

    month = @function.call("month" => target.strftime("%Y-%m"))[:months].first
    lines = month[:categories].flat_map { |c| [ c ] + c[:subcategories] }

    assert lines.none? { |c| c[:percent_spent].include?("not be due") }
  end

  test "a past month has no not-spent-yet list" do
    target = Date.current.beginning_of_month << 1
    past_budget(target)

    assert_not @function.call("month" => target.strftime("%Y-%m"))[:months].first.key?(:not_spent_yet)
  end

  test "counts across the months how often each category went over budget" do
    current_start = Date.current.beginning_of_month
    [ current_start << 1, current_start ].each do |start|
      budget = past_budget(start)
      budget.budget_categories.find { |bc| bc.category == categories(:food_and_drink) }.update!(budgeted_spending: 10)
      accounts(:depository).entries.create!(name: "Synthetic over row", date: start + 1.day, amount: 90,
                                            currency: "USD", entryable: Transaction.new(category: categories(:food_and_drink)))
    end

    result = @function.call("prior_months" => 1)

    assert_equal 2, result[:months_over_budget]["Food & Drink"]
  end

  test "uncategorised spending is a line when there is any" do
    accounts(:depository).entries.create!(name: "Synthetic loose row", date: Date.current.beginning_of_month, amount: 40,
                                          currency: "USD", entryable: Transaction.new)

    line = @function.call({})[:months].first[:categories].find { |c| c[:name] == Category.uncategorized_name }

    assert line, "the Uncategorized line should be in categories"
    assert_operator line[:actual].delete("^0-9.").to_f, :>=, 40
  end

  test "a month whose budget has no amounts set counts as no budget" do
    target = Date.current.beginning_of_month << 1
    Budget.create!(family: @family, start_date: target, end_date: target.end_of_month, currency: @family.currency)

    month = @function.call("month" => target.strftime("%Y-%m"))[:months].first

    assert_equal Assistant::Function::GetBudget::NO_BUDGET_AMOUNTS, month[:budget]
  end

  test "a past month with no budget is not created" do
    target = Date.current.beginning_of_month << 4
    @family.budgets.where(start_date: target).destroy_all

    assert_no_difference "Budget.count" do
      assert_equal Assistant::Function::GetBudget::NO_BUDGET, @function.call("month" => target.strftime("%Y-%m"))[:months].first[:budget]
    end
  end

  test "the current month with no budget is named, and asking does not create one" do
    current = Date.current.beginning_of_month
    @family.budgets.where(start_date: current).destroy_all

    assert_no_difference "Budget.count" do
      assert_equal Assistant::Function::GetBudget::NO_BUDGET, @function.call({})[:months].first[:budget]
    end
  end

  test "description tells the model about months with no budget and the category lists" do
    %w[none over_budget under_half months_over_budget].each { |word| assert_includes @function.description, word }
  end

  test "over_budget follows the budget page: spending with no budget counts, Uncategorized included" do
    budget = Budget.find_or_bootstrap(@family, start_date: Date.current.beginning_of_month, user: @user)
    budget.budget_categories.update_all(budgeted_spending: 50)
    budget.update_columns(budgeted_spending: budget.reload.allocated_spending)
    accounts(:depository).entries.create!(name: "Synthetic loose row", date: Date.current.beginning_of_month, amount: 40,
                                          currency: "USD", entryable: Transaction.new)
    assert Budget.find(budget.id).uncategorized_budget_category.any_over_budget?

    month = @function.call({})[:months].first

    assert_includes month[:over_budget], Category.uncategorized_name
  end

  private
    def food_status(spent:, bills_paid:)
      budget = Budget.find_or_bootstrap(@family, start_date: Date.current.beginning_of_month, user: @user)
      budget.budget_categories.find { |bc| bc.category == categories(:food_and_drink) }.update!(budgeted_spending: 100)
      BudgetCategory.any_instance.stubs(:actual_spending).returns(spent)
      BudgetCategory.any_instance.stubs(:bills_paid).returns(bills_paid)

      @function.call({})[:months].first[:categories].find { |c| c[:name] == "Food & Drink" }[:status]
    end
end
