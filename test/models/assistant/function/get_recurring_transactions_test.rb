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
    assert_equal "$37.00", result[:suggested_totals_by_currency]["USD"]
  end

  def create_weekly_payments(name:, amount:, **entry_attrs)
    account = accounts(:depository)
    5.times.map do |i|
      account.entries.create!(name: name, date: Date.current - 3.days - (i * 7).days, amount: amount,
                              currency: "USD", entryable: Transaction.new(kind: "standard"), **entry_attrs)
    end
  end

  test "finds a weekly payment in the last 90 days that the detector does not list" do
    create_weekly_payments(name: "Synthetic swim school", amount: 30)

    result = @fn.call
    row = result[:repeat_payments_from_history].find { |r| r[:name] == "Synthetic swim school" }

    assert_not_nil row
    assert_equal "weekly", row[:cadence]
    assert_equal 5, row[:occurrences]
    assert_equal "$30.00", row[:typical_amount]
    assert_equal "$130.00", row[:monthly_equivalent]
    assert_equal "$130.00", result[:repeat_payments_monthly_total]
  end

  test "repeat payments from history say whether the amount is fixed and total the fixed ones apart" do
    create_weekly_payments(name: "Synthetic swim school", amount: 30)
    account = accounts(:depository)
    [ 41, 58, 47, 66, 52 ].each_with_index do |amount, i|
      account.entries.create!(name: "Synthetic grocer", date: Date.current - 2.days - (i * 7).days, amount: amount,
                              currency: "USD", entryable: Transaction.new(kind: "standard"))
    end

    result = @fn.call
    rows = result[:repeat_payments_from_history].index_by { |r| r[:name] }

    assert_equal "fixed", rows["Synthetic swim school"][:amount_pattern]
    assert_equal "varies", rows["Synthetic grocer"][:amount_pattern]
    assert_equal "$130.00", result[:repeat_payments_fixed_monthly_total]
  end

  test "repeat payments from history leave out rows that reports do not count" do
    create_weekly_payments(name: "Synthetic excluded weekly", amount: 30, excluded: true)

    result = @fn.call

    assert_not_includes result[:repeat_payments_from_history].map { |r| r[:name] }, "Synthetic excluded weekly"
  end

  test "description tells the model not to offer a write as the first step" do
    assert_includes Assistant::Function::GetRecurringTransactions.description, "repeat_payments_from_history"
    assert_includes Assistant::Function::GetRecurringTransactions.description, "Do not offer to create"
  end
end
