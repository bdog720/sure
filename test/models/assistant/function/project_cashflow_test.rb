require "test_helper"

class Assistant::Function::ProjectCashflowTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @fn = Assistant::Function::ProjectCashflow.new(@user)
    @account = accounts(:depository)
    @this_month = Date.current.beginning_of_month
    @account.entries.where(date: (@this_month << 3)..).destroy_all
  end

  def add(date, amount, kind: "standard")
    @account.entries.create!(name: "Synthetic row", date: date, amount: amount, currency: "USD", entryable: Transaction.new(kind: kind))
  end

  def three_base_months(out_amount, in_amount)
    [ 3, 2, 1 ].each do |n|
      add((@this_month << n) + 5.days, out_amount)
      add((@this_month << n) + 10.days, -in_amount)
    end
  end

  test "has a name and is in the tool list" do
    assert_equal "project_cashflow", @fn.name
    assert_includes Assistant.function_classes, Assistant::Function::ProjectCashflow
  end

  test "labels the coming months with their real year, starting with the rest of this month" do
    through = (@this_month >> 4).strftime("%Y-%m")

    rows = @fn.call("account" => @account.name, "through_month" => through)[:months]

    assert_equal "#{@this_month.strftime('%b %Y')} (rest of month)", rows.first[:month]
    assert_equal (1..4).map { |n| (@this_month >> n).strftime("%b %Y") }, rows.drop(1).map { |r| r[:month] }
  end

  test "repeats the mean of the last 3 full months, and says so" do
    three_base_months(900, 1200)

    result = @fn.call("account" => @account.name, "through_month" => (@this_month >> 1).strftime("%Y-%m"))
    next_month = result[:months].last

    assert_equal "$1,200.00", next_month[:expected_in]
    assert_equal "$900.00", next_month[:expected_out]
    assert_includes result[:base], "3 full months"
  end

  test "a planned payment lowers the balance in its month" do
    three_base_months(900, 900)
    target = @this_month >> 2

    result = @fn.call("account" => @account.name, "through_month" => target.strftime("%Y-%m"),
                      "planned" => [ { "month" => target.strftime("%Y-%m"), "amount" => 2500, "note" => "Synthetic trip" } ])
    row = result[:months].last

    assert_equal "$2,500.00", row[:planned_out]
    assert_includes row[:planned].first, "Synthetic trip"
    assert_equal Money.new(@account.balance - 2500, "USD").format, row[:end_balance]
  end

  test "one-off rows are left out of the base" do
    three_base_months(900, 900)
    add((@this_month << 2) + 12.days, 6000, kind: "one_time")

    row = @fn.call("account" => @account.name, "through_month" => (@this_month >> 1).strftime("%Y-%m"))[:months].last

    assert_equal "$900.00", row[:expected_out]
  end

  test "without an account it covers the cash accounts together, from today's cash total" do
    result = @fn.call("through_month" => (@this_month >> 1).strftime("%Y-%m"))
    group = @user.family.balance_sheet(user: @user).assets.account_groups.find { |g| g.key == "depository" }

    assert_equal group.total_money.format, result[:start_balance]
    assert_equal group.accounts.map(&:name).sort, result[:accounts].sort
  end

  test "an account the user cannot see is not found" do
    member = users(:family_member)
    hidden = accounts(:investment)
    assert_not member.accessible_accounts.exists?(hidden.id)

    assert Assistant::Function::ProjectCashflow.new(member).call("account" => hidden.name)[:error].present?
  end

  test "the prompt sends affordability and future cash questions here and keeps earlier amounts" do
    prompt = Assistant::Configurable::STATIC_INSTRUCTIONS

    assert_includes prompt, "project_cashflow"
    assert_includes prompt, "earlier turns"
  end
end
