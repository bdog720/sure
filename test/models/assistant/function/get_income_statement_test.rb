require "test_helper"

class Assistant::Function::GetIncomeStatementTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @family = @user.family
    @fn = Assistant::Function::GetIncomeStatement.new(@user)
    @params = {
      "start_date" => 1.year.ago.to_date.to_s,
      "end_date" => Date.current.to_s
    }
  end

  test "has correct name" do
    assert_equal "get_income_statement", @fn.name
  end

  test "is not in strict mode" do
    refute @fn.to_definition[:strict]
  end

  test "happy path shape is unchanged" do
    result = @fn.call(@params)

    assert result[:income][:total].present?
    assert result[:expense][:total].present?
    assert result[:income].key?(:by_category)
    assert result[:insights][:net_income].present?
    assert_not result.key?(:monthly_series)
    assert_not result.key?(:previous_period)
  end

  test "group_by month returns one bucket per calendar month" do
    result = @fn.call(@params.merge(
      "start_date" => "2025-01-15",
      "end_date" => "2025-03-10",
      "group_by" => "month"
    ))

    series = result[:monthly_series]

    assert_equal 3, series.size
    assert_equal Date.parse("2025-01-15"), series.first[:start_date]
    assert_equal Date.parse("2025-01-31"), series.first[:end_date]
    assert_equal Date.parse("2025-03-10"), series.last[:end_date]
    series.each do |bucket|
      assert bucket[:income].present?
      assert bucket[:expenses].present?
      assert bucket[:net].present?
    end
  end

  test "group_by month breaks each bucket's expenses down by top-level category" do
    account = accounts(:depository)
    account.entries.create!(
      name: "January dinner", date: Date.parse("2019-01-20"), amount: 40, currency: "USD",
      entryable: Transaction.new(category: categories(:food_and_drink))
    )
    account.entries.create!(
      name: "February restaurant", date: Date.parse("2019-02-10"), amount: 25, currency: "USD",
      entryable: Transaction.new(category: categories(:subcategory))
    )

    result = @fn.call(@params.merge(
      "start_date" => "2019-01-01",
      "end_date" => "2019-02-28",
      "group_by" => "month"
    ))

    january, february = result[:monthly_series]

    assert_equal [ { name: "Food & Drink", total: "$40.00", subcategory_totals: [] } ], january[:expenses_by_category]
    # A subcategory rolls up into its parent and is also listed under it, like the period-wide by_category
    assert_equal [
      { name: "Food & Drink", total: "$25.00", subcategory_totals: [ { name: "Restaurants", total: "$25.00" } ] }
    ], february[:expenses_by_category]
  end

  # Ported from upstream PR commit 816a65bca.
  test "group_by month keeps categories whose parent is missing as top-level" do
    orphan = @family.categories.create!(name: "Orphaned Category")
    orphan.update_column(:parent_id, SecureRandom.uuid)
    accounts(:depository).entries.create!(
      name: "Orphan spend", date: Date.parse("2019-01-20"), amount: 30, currency: "USD",
      entryable: Transaction.new(category: orphan.reload)
    )

    result = @fn.call(@params.merge(
      "start_date" => "2019-01-01",
      "end_date" => "2019-01-31",
      "group_by" => "month"
    ))

    assert_equal [ { name: "Orphaned Category", total: "$30.00", subcategory_totals: [] } ],
      result[:monthly_series].first[:expenses_by_category]
  end

  test "description says each month lists subcategory totals" do
    assert_includes Assistant::Function::GetIncomeStatement.description, "subcategory_totals"
  end

  test "group_by month leaves zero-spend categories out of a bucket" do
    result = @fn.call(@params.merge(
      "start_date" => "2019-01-01",
      "end_date" => "2019-01-31",
      "group_by" => "month"
    ))

    assert_equal [], result[:monthly_series].first[:expenses_by_category]
  end

  test "group_by month with account_ids keeps buckets to totals only" do
    account = @family.accounts.visible.first

    result = @fn.call(@params.merge("account_ids" => [ account.id ], "group_by" => "month"))

    result[:monthly_series].each do |bucket|
      assert_not bucket.key?(:expenses_by_category)
    end
  end

  test "description says what the monthly series holds" do
    assert_includes Assistant::Function::GetIncomeStatement.description, "expenses_by_category"
  end

  test "group_by month caps the bucket count" do
    result = @fn.call(
      "start_date" => "2020-01-01",
      "end_date" => "2025-12-31",
      "group_by" => "month"
    )

    assert_equal "too_many_periods", result[:error]
  end

  test "compare_previous_period returns an equal-length prior window with deltas" do
    result = @fn.call(@params.merge(
      "start_date" => "2025-06-10",
      "end_date" => "2025-06-19",
      "compare_previous_period" => true
    ))

    previous = result[:previous_period]

    assert_equal Date.parse("2025-05-31"), previous[:start_date]
    assert_equal Date.parse("2025-06-09"), previous[:end_date]
    assert previous[:income_change].key?(:amount)
    assert previous[:expenses_change].key?(:percent)
  end

  test "account_ids scopes totals and omits the category breakdown" do
    account = @family.accounts.visible.first

    result = @fn.call(@params.merge("account_ids" => [ account.id ]))

    assert_nil result[:income][:by_category]
    assert result[:breakdown_omitted_reason].present?
    assert result[:net].present?
  end

  test "account_ids results report the selected accounts' invested total when investing is not spending" do
    @family.update!(investment_contributions_as_spending: false)
    account = @family.accounts.visible.first
    other = @family.accounts.visible.where.not(id: account.id).first
    account.entries.create!(date: Date.current, amount: 250, currency: @family.currency, name: "To ISA",
                            entryable: Transaction.new(kind: "investment_contribution"))
    other.entries.create!(date: Date.current, amount: 900, currency: @family.currency, name: "To SIPP",
                          entryable: Transaction.new(kind: "investment_contribution"))

    result = @fn.call(@params.merge("account_ids" => [ account.id ]))

    assert_equal @fn.send(:format_money, 250), result.dig(:invested, :total)
  end

  test "account_ids results omit invested while investing counts as spending" do
    result = @fn.call(@params.merge("account_ids" => [ @family.accounts.visible.first.id ]))

    assert_not result.key?(:invested)
  end

  test "unknown account ids return a soft failure naming them" do
    bogus = SecureRandom.uuid

    result = @fn.call(@params.merge("account_ids" => [ bogus ]))

    assert_equal "unknown_account_ids", result[:error]
    assert_equal [ bogus ], result[:unknown_ids]
  end

  test "inaccessible account ids are treated as unknown" do
    result = Assistant::Function::GetIncomeStatement.new(users(:family_member)).call(
      @params.merge("account_ids" => [ accounts(:investment).id ])
    )

    assert_equal "unknown_account_ids", result[:error]
  end

  test "accounts excluded from reports are rejected instead of returning silent zeros" do
    excluded = @family.accounts.visible.first
    excluded.update!(exclude_from_reports: true)

    result = @fn.call(@params.merge("account_ids" => [ excluded.id ]))

    assert_equal "unknown_account_ids", result[:error]
    assert_includes result[:unknown_ids], excluded.id
  end

  test "invalid dates return an invalid_date error" do
    result = @fn.call("start_date" => "bogus", "end_date" => "2024-01-01")

    assert_equal "invalid_date", result[:error]
  end

  # The assistant and MCP paths run without a session, so Current.user is nil
  # and an unscoped IncomeStatement reports family-wide totals. Every read in
  # this tool must resolve through the user-scoped statement, or the numbers it
  # reports disagree with the account ids it validates against.
  test "totals stay scoped to the requesting user when there is no session" do
    Current.session = nil
    other = users(:family_member)

    foreign = Account.create!(
      family: @family,
      name: "Another members checking",
      currency: "USD",
      balance: 0,
      owner: other,
      accountable: Depository.new
    )
    foreign.entries.create!(
      name: "Spend outside this users finances",
      date: Date.current,
      amount: 1234.56,
      currency: "USD",
      entryable: Transaction.new(category: categories(:food_and_drink))
    )
    @family.reload

    assert_not_includes @user.finance_accounts.pluck(:id), foreign.id,
      "precondition: the foreign account must sit outside the requesting users finances"

    period = Period.custom(
      start_date: Date.parse(@params["start_date"]),
      end_date: Date.parse(@params["end_date"])
    )
    scoped = @family.income_statement(user: @user).expense_totals(period: period).total
    unscoped = @family.income_statement(user: nil).expense_totals(period: period).total

    assert_operator unscoped, :>, scoped,
      "precondition: the unscoped statement must actually differ, or this test proves nothing"

    result = @fn.call(@params)

    assert_equal scoped.to_f.round(2),
      result[:expense][:total].gsub(/[^\d.-]/, "").to_f.round(2)
  end

  test "eligible account validation and reported totals agree on scope" do
    Current.session = nil
    other = users(:family_member)

    foreign = Account.create!(
      family: @family,
      name: "Another members savings",
      currency: "USD",
      balance: 0,
      owner: other,
      accountable: Depository.new
    )

    # Rejected as ineligible, so its money must not reach the totals either.
    result = @fn.call(@params.merge("account_ids" => [ foreign.id ]))

    assert_equal "unknown_account_ids", result[:error]
    assert_includes result[:unknown_ids], foreign.id
  end

  # Synthetic history: data starts mid-March 2019 (a part month), three full
  # months April-June, and the range ends mid-July (another part month).
  def create_synthetic_history
    account = accounts(:depository)
    [
      [ "2019-03-12", 99, :food_and_drink ],
      [ "2019-04-08", 40, :food_and_drink ],
      [ "2019-05-08", 70, :food_and_drink ],
      [ "2019-05-20", 55, :one ],
      [ "2019-06-08", 10, :food_and_drink ],
      [ "2019-07-03", 77, :food_and_drink ]
    ].each do |date, amount, category|
      account.entries.create!(name: "Synthetic #{date}", date: Date.parse(date), amount: amount, currency: "USD",
                              entryable: Transaction.new(category: categories(category)))
    end
  end

  def summary_for_synthetic_history
    create_synthetic_history
    @fn.call("start_date" => "2019-03-01", "end_date" => "2019-07-15", "group_by" => "month")[:monthly_summary]
  end

  test "monthly summary uses full months only and names the months it leaves out" do
    summary = summary_for_synthetic_history

    assert_equal [ "2019-04", "2019-05", "2019-06" ], summary[:full_months]
    assert_equal [ "2019-03", "2019-07" ], summary[:left_out_months].map { |m| m[:month] }
    assert_equal Date.parse("2019-03-12"), summary[:data_start_date]
  end

  test "monthly summary computes mean, median, highest and lowest month of expenses" do
    expenses = summary_for_synthetic_history[:expenses]

    assert_equal "$58.33", expenses[:mean]
    assert_equal "$40.00", expenses[:median]
    assert_equal({ month: "2019-05", amount: "$125.00" }, expenses[:highest])
    assert_equal({ month: "2019-06", amount: "$10.00" }, expenses[:lowest])
  end

  test "monthly summary gives per-category statistics that count months with no spend as zero" do
    by_category = summary_for_synthetic_history[:by_category].index_by { |c| c[:name] }

    food = by_category["Food & Drink"]
    assert_equal "$120.00", food[:total]
    assert_equal "$40.00", food[:mean]
    assert_equal "$40.00", food[:median]
    assert_equal({ month: "2019-05", amount: "$70.00" }, food[:highest])

    test_category = by_category["Test"]
    assert_equal "$18.33", test_category[:mean]
    assert_equal "$0.00", test_category[:median]
    assert_equal 1, test_category[:months_with_spend]
  end

  test "compare_previous_period compares a calendar month with the calendar month before it" do
    create_synthetic_history

    previous = @fn.call("start_date" => "2019-06-01", "end_date" => "2019-06-30",
                        "compare_previous_period" => true)[:previous_period]

    assert_equal Date.parse("2019-05-01"), previous[:start_date]
    assert_equal Date.parse("2019-05-31"), previous[:end_date]
  end

  test "compare_same_period_last_year compares the same dates one year earlier, with a data note" do
    create_synthetic_history

    result = @fn.call("start_date" => "2020-01-01", "end_date" => "2020-06-30",
                      "compare_same_period_last_year" => true)
    last_year = result[:same_period_last_year]

    # The asked-for window is one year earlier; with data from 2019-03-12 only, the main
    # figures cover the dates with data and the full window is kept apart.
    assert_equal Date.parse("2019-01-01"), last_year[:unmatched_full_period][:start_date]
    assert_equal Date.parse("2019-06-30"), last_year[:end_date]
    assert_equal "$274.00", last_year[:expenses]
    assert_includes last_year[:data_note], "111 of 181 days"
    assert last_year.key?(:expense_category_changes)
  end

  test "a last-year period with missing data also compares only the dates that have data on both sides" do
    create_synthetic_history
    account = accounts(:depository)
    account.entries.create!(name: "Synthetic early", date: Date.parse("2020-02-01"), amount: 500, currency: "USD",
                            entryable: Transaction.new(category: categories(:food_and_drink)))
    account.entries.create!(name: "Synthetic later", date: Date.parse("2020-04-08"), amount: 30, currency: "USD",
                            entryable: Transaction.new(category: categories(:food_and_drink)))

    last_year = @fn.call("start_date" => "2020-01-01", "end_date" => "2020-06-30",
                         "compare_same_period_last_year" => true)[:same_period_last_year]
    covered = last_year[:covered_dates_comparison]

    assert_equal [ Date.parse("2019-03-12"), Date.parse("2019-06-30") ], covered[:earlier].values_at(:start_date, :end_date)
    assert_equal [ Date.parse("2020-03-12"), Date.parse("2020-06-30") ], covered[:current].values_at(:start_date, :end_date)
    assert_equal "$274.00", covered[:earlier][:expenses]
    assert_equal "$30.00", covered[:current][:expenses]
    assert_equal [ :data_note, :covered_dates_comparison ], last_year.keys.first(2)
    assert last_year[:data_note].start_with?("The earlier period (2019-01-01 to 2019-06-30) has data for 111 of 181 days")
  end

  test "against a period with missing data the main comparison figures are the covered-date ones" do
    create_synthetic_history
    account = accounts(:depository)
    account.entries.create!(name: "Synthetic early", date: Date.parse("2020-02-01"), amount: 500, currency: "USD",
                            entryable: Transaction.new(category: categories(:food_and_drink)))
    account.entries.create!(name: "Synthetic later", date: Date.parse("2020-04-08"), amount: 30, currency: "USD",
                            entryable: Transaction.new(category: categories(:food_and_drink)))

    last_year = @fn.call("start_date" => "2020-01-01", "end_date" => "2020-06-30",
                         "compare_same_period_last_year" => true)[:same_period_last_year]

    assert_equal Date.parse("2019-03-12"), last_year[:start_date]
    assert_equal "$274.00", last_year[:expenses]
    assert_equal last_year[:covered_dates_comparison][:expenses_change], last_year[:expenses_change]
    assert_equal "$30.00", last_year[:current_expenses]
    full = last_year[:unmatched_full_period]
    assert_equal [ Date.parse("2019-01-01"), "$530.00" ], [ full[:start_date], full[:current_expenses] ]
    assert_includes full[:note], "Do not quote"
  end

  test "category changes against a period with missing data use the covered dates, so they add up to the total change" do
    create_synthetic_history
    account = accounts(:depository)
    account.entries.create!(name: "Synthetic early", date: Date.parse("2020-02-01"), amount: 500, currency: "USD",
                            entryable: Transaction.new(category: categories(:food_and_drink)))
    account.entries.create!(name: "Synthetic later", date: Date.parse("2020-04-08"), amount: 30, currency: "USD",
                            entryable: Transaction.new(category: categories(:food_and_drink)))

    last_year = @fn.call("start_date" => "2020-01-01", "end_date" => "2020-06-30",
                         "compare_same_period_last_year" => true)[:same_period_last_year]
    expected = [
      { name: "Food & Drink", previous: "$219.00", current: "$30.00", change: "-$189.00" },
      { name: "Test", previous: "$55.00", current: "$0.00", change: "-$55.00" }
    ]

    assert_equal expected, last_year[:covered_dates_comparison][:expense_category_changes]
    assert_equal expected, last_year[:expense_category_changes], "no second set of changes over other windows"
  end

  test "compare_previous_period lists category changes, largest first" do
    create_synthetic_history

    changes = @fn.call("start_date" => "2019-06-01", "end_date" => "2019-06-30",
                       "compare_previous_period" => true)[:previous_period][:expense_category_changes]

    assert_equal [ "Food & Drink", "Test" ], changes.map { |c| c[:name] }
    assert_equal({ name: "Food & Drink", previous: "$70.00", current: "$10.00", change: "-$60.00" }, changes.first)
  end

  test "a period that starts before the first transaction says how much of it has data" do
    create_synthetic_history

    result = @fn.call("start_date" => "2019-01-01", "end_date" => "2019-06-30")

    assert_equal Date.parse("2019-03-12"), result[:data_start_date]
    assert_includes result[:data_note], "2019-03-12"
    assert_includes result[:data_note], "111 of 181 days"
    assert_equal :data_note, result.keys.first, "the warning comes first so the model reads it"
  end

  test "monthly summary gives the change between the last two full months by category" do
    latest = summary_for_synthetic_history[:latest_change]

    assert_equal "2019-05", latest[:from]
    assert_equal "2019-06", latest[:to]
    assert_equal "-$115.00", latest[:expenses_change]
    assert_equal({ name: "Food & Drink", previous: "$70.00", current: "$10.00", change: "-$60.00" },
                 latest[:expense_category_changes].first)
  end

  test "insights give a typical month from recent full months, not all history" do
    account = accounts(:depository)
    first_full = Date.current.beginning_of_month - 2.months
    account.entries.create!(name: "Synthetic old", date: first_full, amount: 300, currency: "USD",
                            entryable: Transaction.new(category: categories(:food_and_drink)))
    account.entries.create!(name: "Synthetic recent", date: first_full + 1.month + 4.days, amount: 100, currency: "USD",
                            entryable: Transaction.new(category: categories(:food_and_drink)))

    typical = @fn.call(@params)[:typical_month]

    assert_equal first_full, typical[:window_start]
    assert_equal Date.current.beginning_of_month - 1.day, typical[:window_end]
    assert_equal 2, typical[:full_months]
    assert_equal "$200.00", typical[:mean_expenses]
    assert_not @fn.call(@params)[:insights].key?(:avg_monthly_expenses)
  end

  def create_two_full_months
    account = accounts(:depository)
    first_full = Date.current.beginning_of_month - 2.months
    account.entries.create!(name: "Synthetic grocer", date: first_full, amount: 300, currency: "USD",
                            entryable: Transaction.new(category: categories(:food_and_drink)))
    account.entries.create!(name: "Synthetic grocer", date: first_full + 1.month + 4.days, amount: 100, currency: "USD",
                            entryable: Transaction.new(category: categories(:food_and_drink)))
    account.entries.create!(name: "Synthetic gadget", date: first_full + 1.month + 6.days, amount: 50, currency: "USD",
                            entryable: Transaction.new(category: categories(:one)))
    account.entries.create!(name: "Synthetic salary", date: first_full + 10.days, amount: -1000, currency: "USD",
                            entryable: Transaction.new(category: categories(:income)))
    account.entries.create!(name: "Synthetic salary", date: first_full + 1.month + 10.days, amount: -1000, currency: "USD",
                            entryable: Transaction.new(category: categories(:income)))
    first_full
  end

  test "typical month names its window in words the model can quote" do
    first_full = create_two_full_months

    typical = @fn.call(@params)[:typical_month]

    assert_equal "mean of the 2 full months #{first_full.strftime('%b %Y')} to #{(first_full + 1.month).strftime('%b %Y')}", typical[:label]
  end

  test "typical month gives a suggested budget per spending category with its total" do
    create_two_full_months
    @user.family.budgets.delete_all

    typical = @fn.call(@params)[:typical_month]

    assert_equal [
      { category: "Food & Drink", monthly_budget: "$200.00", months_with_spend: 2, of_months: 2,
        basis: "total over 2 months divided by 2 (spent in 2 of them)" },
      { category: "Test", monthly_budget: "$25.00", months_with_spend: 1, of_months: 2,
        basis: "total over 2 months divided by 2 (spent in 1 of them)" }
    ], typical[:suggested_budget]
    assert_equal "$225.00", typical[:suggested_budget_total]
    assert_equal "$775.00", typical[:left_after_budget]
    assert_equal "$775.00", typical[:mean_net]
  end

  test "a category with only refunds is not a budget line" do
    first_full = create_two_full_months
    accounts(:depository).entries.create!(name: "Synthetic refund", date: first_full + 12.days, amount: -40, currency: "USD",
                                          entryable: Transaction.new(category: categories(:subcategory)))

    names = @fn.call(@params)[:typical_month][:suggested_budget].map { |row| row[:category] }

    assert_not_includes names, "Restaurants"
    assert_not_includes names, "Income"
  end

  test "typical month is a top-level key right after any data note, not inside insights" do
    create_two_full_months

    result = @fn.call(@params)

    assert_not result[:insights].key?(:typical_month)
    assert_equal :typical_month, (result.keys - [ :data_note ]).first
  end

  test "monthly summary points a budget to the typical-month budget" do
    assert_equal "Not for a budget: quote typical_month.suggested_budget and suggested_budget_total instead (each by_category row has its monthly_budget_from_typical_month).",
      summary_for_synthetic_history[:for_a_budget]
  end

  test "monthly summary points a normal month to typical_month" do
    assert_equal "Not for a normal, typical or usual month: quote typical_month (mean_expenses, mean_income, mean_net, label) instead.",
      summary_for_synthetic_history[:for_a_normal_month]
  end

  test "monthly summary names its own window so it is not taken for the typical month" do
    summary = summary_for_synthetic_history

    assert_equal "mean of the 3 full months Apr 2019 to Jun 2019 (the range asked for)", summary[:label]
  end

  test "description defines this year as the calendar year of today's date" do
    assert_includes Assistant::Function::GetIncomeStatement.description,
      "\"This year\" is 1 January of the year in Today's date up to today"
  end

  test "description sends a normal month and a budget to typical_month" do
    description = Assistant::Function::GetIncomeStatement.description

    assert_includes description, "A normal, typical or usual month: quote typical_month"
    assert_includes description, "A budget: quote typical_month.suggested_budget"
  end

  test "typical month names the budget the user already has for this month" do
    create_two_full_months
    budget = Budget.find_or_bootstrap(@user.family, start_date: Date.current.beginning_of_month, user: @user)
    budget.update_columns(budgeted_spending: 400)

    existing = @fn.call(@params)[:typical_month][:existing_budget]

    assert_equal Date.current.strftime("%b %Y"), existing[:month]
    assert_equal "$400.00", existing[:budgeted_spending]
    assert_includes existing[:note], "already has a budget"
  end

  test "the existing budget comes before the suggestion, and each line has its budgeted amount" do
    create_two_full_months
    budget = Budget.find_or_bootstrap(@user.family, start_date: Date.current.beginning_of_month, user: @user)
    budget.update_columns(budgeted_spending: 400)
    budget.budget_categories.find_by!(category: categories(:food_and_drink)).update_columns(budgeted_spending: 180)

    typical = @fn.call(@params)[:typical_month]
    line = typical[:suggested_budget].find { |row| row[:category] == "Food & Drink" }

    assert_operator typical.keys.index(:existing_budget), :<, typical.keys.index(:suggested_budget)
    assert_equal "$180.00", line[:budgeted_now]
  end

  test "typical month has no existing budget when the user has none" do
    create_two_full_months
    @user.family.budgets.delete_all

    assert_not @fn.call(@params)[:typical_month].key?(:existing_budget)
  end

  test "each by_category row of a range summary carries its typical-month budget line" do
    first_full = create_two_full_months
    @user.family.budgets.delete_all

    summary = @fn.call("start_date" => (first_full << 3).to_s, "end_date" => Date.current.to_s, "group_by" => "month")[:monthly_summary]
    rows = summary[:by_category].index_by { |row| row[:name] }

    assert_equal "$200.00", rows["Food & Drink"][:monthly_budget_from_typical_month]
    assert_equal "$25.00", rows["Test"][:monthly_budget_from_typical_month]
  end

  private

    def format_money(amount)
      Money.new(amount, @family.currency).format
    end
end
