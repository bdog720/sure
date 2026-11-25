require "test_helper"

class Assistant::Function::GetBalanceSheetTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @fn = Assistant::Function::GetBalanceSheet.new(@user)
  end

  test "has correct name" do
    assert_equal "get_balance_sheet", @fn.name
  end

  test "is not in strict mode" do
    refute @fn.to_definition[:strict]
  end

  test "default call preserves the established shape" do
    result = @fn.call

    assert result[:net_worth][:current].present?
    assert result[:assets].key?(:monthly_history)
    assert result[:liabilities].key?(:monthly_history)
    assert result[:insights][:debt_to_asset_ratio].present?
  end

  test "named period bounds the history series" do
    result = @fn.call("period" => "last_30_days")

    series = result[:net_worth][:monthly_history]

    assert series[:start_date] >= 31.days.ago.to_date
  end

  test "invalid custom dates return an invalid_date error" do
    result = @fn.call("start_date" => "not-a-date", "end_date" => "2024-01-01")

    assert_equal "invalid_date", result[:error]
  end

  test "a reversed custom range returns the structured error" do
    result = @fn.call("start_date" => "2025-06-01", "end_date" => "2025-01-01")

    assert_equal "invalid_date", result[:error]
  end

  test "too many points returns an error instead of a giant series" do
    result = @fn.call("period" => "last_10_years", "interval" => "1 day")

    assert_equal "too_many_points", result[:error]
  end

  test "gives the cash total as the balance sheet page shows it, with its accounts" do
    group = @user.family.balance_sheet(user: @user).assets.account_groups.find { |g| g.key == "depository" }

    cash = @fn.call({})[:cash]

    assert_equal group.total_money.format, cash[:total]
    assert_equal group.accounts.map(&:name).sort, cash[:accounts].map { |a| a[:name] }.sort
  end

  test "says how many months of typical spending the cash covers" do
    Assistant::Function::GetIncomeStatement.any_instance.stubs(:typical_expenses).returns(
      { amount: 1000.to_d, label: "mean of the 12 full months Nov 2025 to Oct 2026" })
    group = @user.family.balance_sheet(user: @user).assets.account_groups.find { |g| g.key == "depository" }

    cash = @fn.call({})[:cash]

    assert_equal (group.total / 1000).round(1).to_s, cash[:months_covered]
    assert_equal "$1,000.00", cash[:typical_monthly_expenses]
    assert_includes cash[:typical_label], "12 full months"
  end

  test "the accounts tool sends a cash total here" do
    assert_includes Assistant::Function::GetAccounts.description, "get_balance_sheet"
  end
end
