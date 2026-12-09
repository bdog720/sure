require "test_helper"

class Assistant::Function::GetRecurringTransactionsTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @family = @user.family
    @fn = Assistant::Function::GetRecurringTransactions.new(@user)
  end

  test "has correct name" do
    assert_equal "get_recurring_transactions", @fn.name
  end

  test "has a description" do
    assert_not_empty @fn.description
  end

  test "is not in strict mode" do
    refute @fn.to_definition[:strict]
  end

  test "defaults to active recurring transactions only" do
    result = @fn.call

    names = result[:recurring_transactions].map { |rt| rt[:name] }

    assert_includes names, "Netflix"
    assert_not_includes names, "Amazon"
    assert result[:recurring_transactions].all? { |rt| rt[:status] == "active" }
  end

  test "status all returns inactive items too" do
    result = @fn.call("status" => "all")

    assert_includes result[:recurring_transactions].map { |rt| rt[:name] }, "Amazon"
  end

  test "upcoming_within_days windows on next expected date" do
    result = @fn.call("upcoming_within_days" => 2)

    assert_empty result[:recurring_transactions]

    wide = @fn.call("upcoming_within_days" => 30)

    assert_includes wide[:recurring_transactions].map { |rt| rt[:name] }, "Netflix"
  end

  test "totals sum active items per currency and exclude transfers" do
    checking = @family.accounts.visible.first
    savings = @family.accounts.visible.second

    @family.recurring_transactions.create!(
      name: "Vault transfer",
      account: checking,
      destination_account: savings,
      amount: 500,
      currency: "USD",
      expected_day_of_month: 1,
      last_occurrence_date: 1.month.ago.to_date,
      next_expected_date: 1.month.from_now.to_date,
      status: "active",
      occurrence_count: 4
    )

    result = @fn.call("status" => "all")
    transfer_row = result[:recurring_transactions].find { |rt| rt[:name] == "Vault transfer" }

    assert transfer_row[:is_transfer]
    assert_equal "$15.99", result[:totals_by_currency]["USD"]
    assert_equal false, result[:truncated]
    assert_equal result[:recurring_transactions].size, result[:total_results]
  end

  test "does not return another family's recurring transactions" do
    result = Assistant::Function::GetRecurringTransactions.new(users(:empty)).call("status" => "all")

    assert_empty result[:recurring_transactions]
  end

  test "lists the detector's suggested rows apart from the confirmed ones, with their own total" do
    @family.recurring_transactions.create!(
      name: "Synthetic water bill", account: @family.accounts.visible.first,
      amount: 37, currency: "USD", expected_day_of_month: 9,
      last_occurrence_date: 20.days.ago.to_date, next_expected_date: 10.days.from_now.to_date,
      status: "suggested", occurrence_count: 3
    )

    result = @fn.call

    assert result[:recurring_transactions].all? { |rt| rt[:status] == "active" }
    assert_equal [ "Synthetic water bill" ], result[:suggested_by_sure].map { |rt| rt[:name] }
    assert_equal "$37.00", result[:monthly_bills_total][:suggested_by_sure]
  end

  def create_weekly_payments(name:, amount:, **entry_attrs)
    account = accounts(:depository)
    5.times.map do |i|
      account.entries.create!(name: name, date: Date.current - 3.days - (i * 7).days, amount: amount,
                              currency: "USD", entryable: Transaction.new(kind: "standard"), **entry_attrs)
    end
  end

  def create_varying_payments(name:, amounts:, gap_days:)
    account = accounts(:depository)
    amounts.each_with_index do |amount, i|
      account.entries.create!(name: name, date: Date.current - 2.days - (i * gap_days).days, amount: amount,
                              currency: "USD", entryable: Transaction.new(kind: "standard"))
    end
  end

  test "finds a weekly bill in the last 90 days that the detector does not list" do
    create_weekly_payments(name: "Synthetic swim school", amount: 30)

    result = @fn.call
    row = result[:bills_from_history].find { |r| r[:name] == "Synthetic swim school" }

    assert_not_nil row
    assert_equal "weekly", row[:cadence]
    assert_equal 5, row[:occurrences]
    assert_equal "$30.00", row[:typical_amount]
    assert_equal "$130.00", row[:monthly_equivalent]
    assert_equal "$130.00", result[:monthly_bills_total][:from_history]
  end

  test "a bill found in history has a next expected date after today, from its cadence" do
    create_weekly_payments(name: "Synthetic swim school", amount: 30)

    row = @fn.call[:bills_from_history].find { |r| r[:name] == "Synthetic swim school" }

    assert_equal row[:last_date] + 7, row[:next_expected_date]
    assert_operator row[:next_expected_date], :>, Date.current
    assert_includes row[:next_date_note], "estimated"
  end

  test "a monthly bill found in history moves on by calendar months until after today" do
    account = accounts(:depository)
    [ 10, 40, 70 ].each do |days_ago|
      account.entries.create!(name: "Synthetic gym", date: Date.current - days_ago.days, amount: 55,
                              currency: "USD", entryable: Transaction.new(kind: "standard"))
    end

    row = @fn.call[:bills_from_history].find { |r| r[:name] == "Synthetic gym" }
    expected = row[:last_date]
    expected = expected >> 1 while expected <= Date.current

    assert_equal "monthly", row[:cadence]
    assert_equal expected, row[:next_expected_date]
  end

  test "suggested income is listed apart and stays out of the bills totals" do
    account = @family.accounts.visible.first
    @family.recurring_transactions.create!(
      name: "Synthetic water bill", account: account, amount: 37, currency: "USD", expected_day_of_month: 9,
      last_occurrence_date: 20.days.ago.to_date, next_expected_date: 10.days.from_now.to_date,
      status: "suggested", occurrence_count: 3
    )
    @family.recurring_transactions.create!(
      name: "Synthetic salary", account: account, amount: -900, currency: "USD", expected_day_of_month: 15,
      last_occurrence_date: 10.days.ago.to_date, next_expected_date: 20.days.from_now.to_date,
      status: "suggested", occurrence_count: 3, bill_type: "income"
    )

    result = @fn.call

    assert_equal [ "Synthetic water bill" ], result[:suggested_by_sure].map { |rt| rt[:name] }
    assert_equal [ "Synthetic salary" ], result[:suggested_income_by_sure].map { |rt| rt[:name] }
    assert_equal "$37.00", result[:monthly_bills_total][:suggested_by_sure]
    assert_equal "$52.99", result[:monthly_bills_total][:total]
  end

  test "an explicit active status still returns the suggested and history lists" do
    create_weekly_payments(name: "Synthetic swim school", amount: 30)

    result = @fn.call("status" => "active")

    assert_includes result[:bills_from_history].map { |r| r[:name] }, "Synthetic swim school"
    assert result.key?(:suggested_by_sure)
  end

  test "status all or a date window returns that list alone" do
    assert_not @fn.call("status" => "all").key?(:bills_from_history)
    assert_not @fn.call("upcoming_within_days" => 30).key?(:bills_from_history)
  end

  test "weekly payments with varying amounts are everyday spending, a monthly one is a bill" do
    create_varying_payments(name: "Synthetic grocer", amounts: [ 41, 58, 47, 66, 52 ], gap_days: 7)
    create_varying_payments(name: "Synthetic power", amounts: [ 120, 175, 140 ], gap_days: 30)

    result = @fn.call

    assert_includes result[:everyday_spending_from_history].map { |r| r[:name] }, "Synthetic grocer"
    assert_not_includes result[:bills_from_history].map { |r| r[:name] }, "Synthetic grocer"
    assert_includes result[:bills_from_history].map { |r| r[:name] }, "Synthetic power"
  end

  test "one total adds confirmed, suggested and history bills" do
    create_weekly_payments(name: "Synthetic swim school", amount: 30)
    @family.recurring_transactions.create!(
      name: "Synthetic water bill", account: @family.accounts.visible.first,
      amount: 37, currency: "USD", expected_day_of_month: 9,
      last_occurrence_date: 20.days.ago.to_date, next_expected_date: 10.days.from_now.to_date,
      status: "suggested", occurrence_count: 3
    )

    result = @fn.call

    # $15.99 confirmed (fixture) + $37.00 suggested + $130.00 from history
    assert_equal({ confirmed: "$15.99", suggested_by_sure: "$37.00", from_history: "$130.00", total: "$182.99",
                   how: "total = confirmed + suggested_by_sure + from_history. Quote total; do not add the parts again." },
                 result[:monthly_bills_total])
    %i[suggested_totals_by_currency bills_from_history_monthly_total all_bills_monthly_total].each do |key|
      assert_not result.key?(key), "#{key}: one bills total only, so the model cannot add a part twice"
    end
  end

  test "repeat payments from history leave out rows that reports do not count" do
    create_weekly_payments(name: "Synthetic excluded weekly", amount: 30, excluded: true)

    result = @fn.call
    names = (result[:bills_from_history] + result[:everyday_spending_from_history]).map { |r| r[:name] }

    assert_not_includes names, "Synthetic excluded weekly"
  end

  test "a suggested row whose payments reports leave out is not a bill and stays out of the totals" do
    account = accounts(:depository)
    3.times do |i|
      account.entries.create!(name: "Synthetic interest charged", date: Date.current - 5.days - (i * 30).days, amount: 400,
                              currency: "USD", excluded: true, entryable: Transaction.new(kind: "standard"))
    end
    @family.recurring_transactions.create!(
      name: "Synthetic interest charged", account: account, amount: 400, currency: "USD", expected_day_of_month: 1,
      last_occurrence_date: 5.days.ago.to_date, next_expected_date: 25.days.from_now.to_date,
      status: "suggested", occurrence_count: 3
    )

    result = @fn.call

    assert_not result.key?(:suggested_not_counted_in_reports)
    assert_equal 1, result[:left_out_detected_rows][:count]
    assert_includes result[:left_out_detected_rows][:reason], "not bills"
    assert_equal "$0.00", result[:monthly_bills_total][:suggested_by_sure]
    assert_equal "$15.99", result[:monthly_bills_total][:total]
  end

  # Real-data retests of -17, -18 and 0.7.7-hl-1: the bills list left out the
  # loan interest that Sure suggests, while the Recurring page shows it. A
  # sentence of its own reached 1 of 3 synthetic answers; a row in the
  # suggested list, marked outside the total, 2 of 3, with every total right.
  test "a suggested row whose payments reports leave out is in the suggested list, marked outside the total" do
    account = accounts(:depository)
    3.times do |i|
      account.entries.create!(name: "Synthetic interest charged", date: Date.current - 5.days - (i * 30).days, amount: 400,
                              currency: "USD", excluded: true, entryable: Transaction.new(kind: "standard"))
    end
    @family.recurring_transactions.create!(
      name: "Synthetic interest charged", account: account, amount: 400, currency: "USD", expected_day_of_month: 1,
      last_occurrence_date: 5.days.ago.to_date, next_expected_date: 25.days.from_now.to_date,
      status: "suggested", occurrence_count: 3
    )

    result = @fn.call
    row = result[:suggested_by_sure].find { |rt| rt[:name] == "Synthetic interest charged" }

    assert row, "the loan interest Sure suggests is listed"
    assert_equal "no: suggested by Sure, not confirmed", row[:set_up_in_sure]
    assert_match(/\Ano: its payments are left out of the reports/, row[:in_bills_total])
    assert_equal "$0.00", result[:monthly_bills_total][:suggested_by_sure]
    assert_equal "$15.99", result[:monthly_bills_total][:total]
  end

  test "a suggested row with no matching payments stays a bill" do
    @family.recurring_transactions.create!(
      name: "Synthetic water bill", account: accounts(:depository), amount: 37, currency: "USD", expected_day_of_month: 9,
      last_occurrence_date: 20.days.ago.to_date, next_expected_date: 10.days.from_now.to_date,
      status: "suggested", occurrence_count: 3
    )

    assert_equal [ "Synthetic water bill" ], @fn.call[:suggested_by_sure].map { |rt| rt[:name] }
  end

  test "bills from history say they are not set up in Sure" do
    create_weekly_payments(name: "Synthetic swim school", amount: 30)

    row = @fn.call[:bills_from_history].find { |r| r[:name] == "Synthetic swim school" }

    assert_equal "found in history, not set up in Sure", row[:status]
    assert_includes Assistant::Function::GetRecurringTransactions.description, "Never call them confirmed"
  end

  test "description tells the model not to offer a write as the first step" do
    assert_includes Assistant::Function::GetRecurringTransactions.description, "monthly_bills_total"
    assert_includes Assistant::Function::GetRecurringTransactions.description, "Do not offer to create"
  end

  test "each bill says whether it is set up in Sure" do
    account = @family.accounts.visible.first
    @family.recurring_transactions.create!(name: "Synthetic gym", account: account, amount: 30, currency: "USD", expected_day_of_month: 4,
                                           last_occurrence_date: 20.days.ago.to_date, next_expected_date: 10.days.from_now.to_date,
                                           status: "active", occurrence_count: 4)
    @family.recurring_transactions.create!(name: "Synthetic water bill", account: account, amount: 37, currency: "USD", expected_day_of_month: 9,
                                           last_occurrence_date: 20.days.ago.to_date, next_expected_date: 10.days.from_now.to_date,
                                           status: "suggested", occurrence_count: 3)

    result = @fn.call({})
    gym = result[:recurring_transactions].find { |r| r[:name] == "Synthetic gym" }
    water = result[:suggested_by_sure].find { |r| r[:name] == "Synthetic water bill" }

    assert_equal "yes", gym[:set_up_in_sure]
    assert_equal "no: suggested by Sure, not confirmed", water[:set_up_in_sure]
  end

  test "a next expected date that has passed moves to the next one after today, with a note" do
    passed = Date.current - 10.days
    @family.recurring_transactions.create!(name: "Synthetic gym", account: @family.accounts.visible.first, amount: 30, currency: "USD",
                                           expected_day_of_month: passed.day, last_occurrence_date: passed << 1,
                                           next_expected_date: passed, status: "active", occurrence_count: 4)

    row = @fn.call({})[:recurring_transactions].find { |r| r[:name] == "Synthetic gym" }

    assert_operator row[:next_expected_date], :>=, Date.current
    assert_equal passed.day, row[:next_expected_date].day unless passed.day > row[:next_expected_date].end_of_month.day
    assert_includes row[:next_date_note], passed.iso8601
  end
end
