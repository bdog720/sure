require "test_helper"

class Assistant::Function::GetAccountMonthsTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @fn = Assistant::Function::GetAccountMonths.new(@user)
    @account = accounts(:depository)
    @other = accounts(:credit_card)
    @last_month = Date.current.beginning_of_month << 1
  end

  def transfer_in(date, amount, status: "confirmed")
    kind = status == "confirmed" ? "funds_movement" : "standard"
    out = @other.entries.create!(name: "Synthetic top-up", date: date, amount: amount, currency: "USD", entryable: Transaction.new(kind: kind))
    inn = @account.entries.create!(name: "Synthetic top-up", date: date, amount: -amount, currency: "USD", entryable: Transaction.new(kind: kind))
    Transfer.create!(outflow_transaction: out.entryable, inflow_transaction: inn.entryable, status: status)
  end

  def spend(date, amount)
    @account.entries.create!(name: "Synthetic shop", date: date, amount: amount, currency: "USD", entryable: Transaction.new(kind: "standard"))
  end

  def month_row(result, date)
    result[:months].find { |m| m[:month] == date.strftime("%b %Y") }
  end

  test "has a name and needs an account" do
    assert_equal "get_account_months", @fn.name
    assert_includes @fn.params_schema[:required], "account"
  end

  test "splits each full month into money transferred in from own accounts and money spent" do
    @account.entries.where(date: @last_month..@last_month.end_of_month).destroy_all
    transfer_in(@last_month + 2.days, 300)
    transfer_in(@last_month + 9.days, 300)
    spend(@last_month + 4.days, 120)
    spend(@last_month + 11.days, 80)

    row = month_row(@fn.call("account" => @account.name, "months" => 1), @last_month)

    assert_equal "$600.00", row[:transferred_in]
    assert_equal "$200.00", row[:spent]
    assert_equal "$0.00", row[:other_money_in]
  end

  test "gives the balance at the end of each month with its date" do
    Balance.where(account: @account).delete_all
    Balance.create!(account: @account, date: @last_month.end_of_month - 1.day, balance: 1234, currency: "USD")

    row = month_row(@fn.call("account" => @account.name, "months" => 1), @last_month)

    assert_equal "$1,234.00", row[:end_balance]
    assert_equal (@last_month.end_of_month - 1.day).iso8601, row[:end_balance_date].to_s
  end

  test "a balance change that no line explains gets its own line, so the lines add up" do
    @account.entries.where(date: @last_month..@last_month.end_of_month).destroy_all
    Balance.where(account: @account).delete_all
    Balance.create!(account: @account, date: @last_month - 1.day, balance: 1000, currency: "USD")
    Balance.create!(account: @account, date: @last_month.end_of_month, balance: 1200, currency: "USD")
    transfer_in(@last_month + 2.days, 100)
    spend(@last_month + 4.days, 40)

    row = month_row(@fn.call("account" => @account.name, "months" => 1), @last_month)

    assert_equal "$1,000.00", row[:start_balance]
    assert_equal "$140.00", row[:other_change]
    assert_equal "$1,200.00", row[:end_balance]
  end

  test "other_change is zero when the lines explain the balance" do
    @account.entries.where(date: @last_month..@last_month.end_of_month).destroy_all
    Balance.where(account: @account).delete_all
    Balance.create!(account: @account, date: @last_month - 1.day, balance: 1000, currency: "USD")
    Balance.create!(account: @account, date: @last_month.end_of_month, balance: 1060, currency: "USD")
    transfer_in(@last_month + 2.days, 100)
    spend(@last_month + 4.days, 40)

    row = month_row(@fn.call("account" => @account.name, "months" => 1), @last_month)

    assert_equal "$0.00", row[:other_change]
  end

  test "a month before the account opened says it did not exist yet" do
    opened = @last_month + 5.days
    @account.entries.where("date < ?", opened).destroy_all
    Balance.where(account: @account).where("date < ?", opened).delete_all
    Balance.create!(account: @account, date: opened, balance: 50, currency: "USD")
    before = @last_month << 1

    row = month_row(@fn.call("account" => @account.name, "months" => 2), before)

    assert_includes row[:end_balance], "did not exist yet"
    assert_includes row[:end_balance], opened.strftime("%-d %b %Y")
  end

  test "the description asks for every line that is not zero" do
    assert_includes Assistant::Function::GetAccountMonths.description, "Quote every line that is not $0.00"
  end

  def transfer_out(date, amount)
    out = @account.entries.create!(name: "Synthetic move", date: date, amount: amount, currency: "USD", entryable: Transaction.new(kind: "funds_movement"))
    inn = @other.entries.create!(name: "Synthetic move", date: date, amount: -amount, currency: "USD", entryable: Transaction.new(kind: "funds_movement"))
    Transfer.create!(outflow_transaction: out.entryable, inflow_transaction: inn.entryable, status: "confirmed")
  end

  test "each month has one plain sentence with the start, every line that is not zero, and the end" do
    @account.entries.where(date: @last_month..@last_month.end_of_month).destroy_all
    Balance.where(account: @account).delete_all
    Balance.create!(account: @account, date: @last_month - 1.day, balance: 1000, currency: "USD")
    Balance.create!(account: @account, date: @last_month.end_of_month, balance: 1055, currency: "USD")
    transfer_in(@last_month + 2.days, 100)
    spend(@last_month + 4.days, 40)
    transfer_out(@last_month + 6.days, 5)

    row = month_row(@fn.call("account" => @account.name, "months" => 1), @last_month)

    assert_equal "Start $1,000.00 + transferred in $100.00 - spent $40.00 - transferred out $5.00 = end $1,055.00", row[:in_words]
  end

  test "the sentence names other money in as not a transfer, and an unexplained change" do
    @account.entries.where(date: @last_month..@last_month.end_of_month).destroy_all
    Balance.where(account: @account).delete_all
    Balance.create!(account: @account, date: @last_month - 1.day, balance: 1000, currency: "USD")
    Balance.create!(account: @account, date: @last_month.end_of_month, balance: 1020, currency: "USD")
    @account.entries.create!(name: "Synthetic refund", date: @last_month + 3.days, amount: -30, currency: "USD", entryable: Transaction.new(kind: "standard"))

    row = month_row(@fn.call("account" => @account.name, "months" => 1), @last_month)

    assert_equal "Start $1,000.00 + other money in (not a transfer) $30.00 - other change $10.00 = end $1,020.00", row[:in_words]
  end

  test "in_words comes right after the month, and the prompt asks for it" do
    Balance.create!(account: @account, date: @last_month - 40.days, balance: 1000, currency: "USD")
    row = @fn.call("account" => @account.name, "months" => 1)[:months].first

    assert_equal %i[month in_words], row.keys.first(2)
    assert_includes Assistant::Configurable::STATIC_INSTRUCTIONS, "quote each month's in_words sentence as it is"
  end

  test "the description asks for the sentence, not the field names" do
    assert_includes Assistant::Function::GetAccountMonths.description, "Quote in_words for each month"
  end

  test "covers the last N full months, oldest first, with a label" do
    result = @fn.call("account" => @account.name, "months" => 3)

    assert_equal [ 3, 2, 1 ].map { |n| (Date.current.beginning_of_month << n).strftime("%b %Y") }, result[:months].map { |m| m[:month] }
    assert_includes result[:label], "3 full months"
  end

  test "an unconfirmed transfer counts as other money in and is named" do
    @account.entries.where(date: @last_month..@last_month.end_of_month).destroy_all
    transfer_in(@last_month + 2.days, 300, status: "pending")

    result = @fn.call("account" => @account.name, "months" => 1)

    assert_equal "$300.00", month_row(result, @last_month)[:other_money_in]
    assert_includes result[:unconfirmed_transfers], "1 row"
  end

  test "finds only accounts the user can see, by name or id" do
    member = users(:family_member)
    hidden = accounts(:investment)
    assert_not member.accessible_accounts.exists?(hidden.id)

    result = Assistant::Function::GetAccountMonths.new(member).call("account" => hidden.name)

    assert result[:error].present?
    assert_not_includes result[:accounts], hidden.name
    assert_equal @account.name, @fn.call("account" => @account.id)[:account]
  end

  test "the income statement and accounts descriptions send account flows here" do
    assert_includes Assistant.function_classes, Assistant::Function::GetAccountMonths
    assert_includes Assistant::Function::GetIncomeStatement.description, "get_account_months"
    assert_includes Assistant::Function::GetAccounts.description, "get_account_months"
  end
end
