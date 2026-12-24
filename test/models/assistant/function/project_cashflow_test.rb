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

    assert_match(/\A#{@this_month.strftime('%b %Y')} \(rest of month, from \d+ #{@this_month.strftime('%b')}\)\z/, rows.first[:month])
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

  # The retest of -17 sent a trip deposit as a negative amount, so it was added to the cash.
  test "a planned item of kind payment lowers the balance even when the amount is negative" do
    three_base_months(900, 900)
    target = @this_month >> 2

    result = @fn.call("account" => @account.name, "through_month" => target.strftime("%Y-%m"),
                      "planned" => [ { "month" => target.strftime("%Y-%m"), "amount" => -500, "kind" => "payment", "note" => "Synthetic deposit" } ])
    row = result[:months].last

    assert_equal "$500.00", row[:planned_out]
    assert_equal Money.new(@account.balance - 500, "USD").format, row[:end_balance]
  end

  test "a planned item of kind income raises the balance even when the amount is positive" do
    three_base_months(900, 900)
    target = @this_month >> 2

    result = @fn.call("account" => @account.name, "through_month" => target.strftime("%Y-%m"),
                      "planned" => [ { "month" => target.strftime("%Y-%m"), "amount" => 500, "kind" => "income", "note" => "Synthetic refund" } ])
    row = result[:months].last

    assert_equal "-$500.00", row[:planned_out]
    assert_equal Money.new(@account.balance + 500, "USD").format, row[:end_balance]
  end

  test "params_schema requires month, amount and kind (payment or income) for each item" do
    item = @fn.params_schema[:properties][:planned][:items]

    assert_equal %w[payment income], item[:properties][:kind][:enum]
    assert_equal %w[month amount kind], item[:required]
  end

  # With out/in, the -18 synthetic run still sent a trip deposit as "in" (1 of 3).
  test "the description says a deposit the user pays is a payment" do
    assert_includes @fn.description, "a deposit the user pays (for a trip, a booking or a purchase) is a payment"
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

  test "the rest of this month starts the day after the last imported row and follows the days of the base months" do
    travel_to(@this_month + 25.days) do
      [ 3, 2, 1 ].each do |n|
        add((@this_month << n) + 9.days, -1200)   # pay on the 10th
        add((@this_month << n) + 27.days, 3000)   # loan repayment on the 28th
      end
      add(@this_month + 17.days, 40)              # last import: the 18th

      result = @fn.call("account" => @account.name, "through_month" => @this_month.strftime("%Y-%m"))
      rest = result[:months].first

      assert_includes result[:data_as_of], (@this_month + 17.days).strftime("%-d %b %Y")
      assert_equal "#{@this_month.strftime('%b %Y')} (rest of month, from 19 #{@this_month.strftime('%b')})", rest[:month]
      assert_equal "$0.00", rest[:expected_in]
      assert_equal "$3,000.00", rest[:expected_out]
      assert_equal Money.new(@account.balance - 3000, "USD").format, rest[:end_balance]
    end
  end

  test "the lowest balance is the low point inside a month, with its day, not only a month-end" do
    travel_to(@this_month + 25.days) do
      [ 3, 2, 1 ].each do |n|
        add((@this_month << n) + 4.days, 3000)    # bills on the 5th
        add((@this_month << n) + 19.days, -3000)  # pay on the 20th
      end
      add(@this_month + 24.days, 1)               # last import: the 25th
      next_month = @this_month >> 1

      result = @fn.call("account" => @account.name, "through_month" => next_month.strftime("%Y-%m"))
      low = Money.new(@account.balance - 3000, "USD").format

      assert_equal Money.new(@account.balance, "USD").format, result[:months].last[:end_balance]
      assert_equal "#{low} on about #{(next_month + 4.days).strftime('%-d %b %Y')}", result[:months].last[:lowest_in_month]
      assert_includes result[:lowest_balance], low
      assert_includes result[:lowest_balance], (next_month + 4.days).strftime("%-d %b %Y")
    end
  end

  test "rows dated after today do not move the start" do
    travel_to(@this_month + 25.days) do
      add(@this_month + 9.days, 10)
      add(@this_month + 27.days, 10) # scheduled, not yet happened

      result = @fn.call("account" => @account.name)

      assert_includes result[:data_as_of], (@this_month + 9.days).strftime("%-d %b %Y")
    end
  end

  test "the lowest balance says it stays above $0, without the same amount twice" do
    travel_to(@this_month + 25.days) do
      [ 3, 2, 1 ].each do |n|
        add((@this_month << n) + 4.days, 3000)
        add((@this_month << n) + 19.days, -3000)
      end
      add(@this_month + 24.days, 1)

      result = @fn.call("account" => @account.name, "through_month" => (@this_month >> 1).strftime("%Y-%m"))
      low = Money.new(@account.balance - 3000, "USD").format

      assert_includes result[:lowest_balance], "it stays above $0"
      assert_equal 1, result[:lowest_balance].scan(low).size
    end
  end

  test "a through_month that is already past moves on to the same month next year, with a note" do
    travel_to(@this_month + 25.days) do
      past = @this_month << 9

      result = @fn.call("account" => @account.name, "through_month" => past.strftime("%Y-%m"))

      assert_equal (past >> 12).strftime("%b %Y"), result[:months].last[:month]
      assert_includes result[:month_notes].join, "#{past.strftime('%b %Y')} is past; shown as #{(past >> 12).strftime('%b %Y')}"
    end
  end

  test "a planned payment in a past month counts in that month next year, and the projection reaches it" do
    travel_to(@this_month + 25.days) do
      three_base_months(900, 900)
      past = @this_month << 9
      coming = past >> 12

      result = @fn.call("account" => @account.name, "through_month" => (@this_month >> 1).strftime("%Y-%m"),
                        "planned" => [ { "month" => past.strftime("%Y-%m"), "amount" => 2500, "note" => "Synthetic trip" } ])
      row = result[:months].find { |r| r[:month] == coming.strftime("%b %Y") }

      assert row, "the projection must run to #{coming.strftime('%b %Y')}"
      assert_equal "$2,500.00", row[:planned_out]
      assert_includes result[:month_notes].join, "shown as #{coming.strftime('%b %Y')}"
    end
  end

  test "months_covered gives the cover with and without the planned payments" do
    three_base_months(900, 900)
    target = @this_month >> 2

    result = @fn.call("account" => @account.name, "through_month" => target.strftime("%Y-%m"),
                      "planned" => [ { "month" => target.strftime("%Y-%m"), "amount" => 1800, "note" => "Synthetic trip" } ])
    match = result[:months_covered].match(/covers about (-?[\d.]+) months of the base spending; without the planned payments it would cover about (-?[\d.]+) months\./)

    assert match, result[:months_covered]
    assert_in_delta 2.0, match[2].to_f - match[1].to_f, 0.001
  end

  test "the lowest balance says how far it goes below $0" do
    travel_to(@this_month + 25.days) do
      big = @account.balance + 500
      [ 3, 2, 1 ].each do |n|
        add((@this_month << n) + 4.days, big)
        add((@this_month << n) + 19.days, -big)
      end
      add(@this_month + 24.days, 1)

      result = @fn.call("account" => @account.name, "through_month" => (@this_month >> 1).strftime("%Y-%m"))

      assert_includes result[:lowest_balance], "about $500.00 below $0"
    end
  end

  test "months_covered is a sentence that says what it covers and when" do
    three_base_months(900, 900)

    result = @fn.call("account" => @account.name, "through_month" => (@this_month >> 2).strftime("%Y-%m"))

    assert_match(/\AAt the end of #{(@this_month >> 2).strftime('%b %Y')} the cash covers about [\d.]+ months of the base spending\.\z/, result[:months_covered])
  end

  test "months_covered divides by one month of base spending, not by a third of it" do
    three_base_months(900, 900)

    result = @fn.call("account" => @account.name, "through_month" => (@this_month >> 1).strftime("%Y-%m"))
    end_balance = result[:months].last[:end_balance].delete("$,").to_d

    assert_includes result[:months_covered], "covers about #{(end_balance / 900).round(1)} months"
  end

  test "the prompt says to name a moved month and never to ask which year" do
    prompt = Assistant::Configurable::STATIC_INSTRUCTIONS

    assert_includes prompt, "month_notes"
    assert_includes prompt, "never ask the user which year"
  end

  test "the prompt forbids the field name before the first line" do
    assert_includes Assistant::Configurable::STATIC_INSTRUCTIONS, "Do not write the field name"
  end

  test "the prompt sends affordability and future cash questions here and keeps earlier amounts" do
    prompt = Assistant::Configurable::STATIC_INSTRUCTIONS

    assert_includes prompt, "project_cashflow"
    assert_includes prompt, "earlier turns"
  end

  test "the prompt starts the answer with say_first and leaves the decision to the user" do
    prompt = Assistant::Configurable::STATIC_INSTRUCTIONS

    assert_includes prompt, "say_first"
    assert_includes prompt, "never a firm yes or no"
    assert_includes prompt, "Never write \"you can afford\""
  end

  test "the result starts with one line that gives the data date, the start and the base months" do
    travel_to(@this_month + 25.days) do
      add(@this_month + 17.days, 40)

      result = @fn.call("account" => @account.name)
      line = result[:say_first]

      assert_equal :say_first, result.keys.first
      assert_includes line, "Data up to #{(@this_month + 17.days).strftime('%-d %b %Y')}"
      assert_includes line, "projection from #{(@this_month + 18.days).strftime('%-d %b %Y')}"
      assert_includes line, "estimate"
      assert_includes line, (@this_month << 3).strftime("%b %Y")
    end
  end

  test "the low point uses the real days of each base month, so pay on different days does not hide it" do
    travel_to(@this_month + 25.days) do
      { 3 => 7, 2 => 14, 1 => 21 }.each do |n, pay_day|
        start = @this_month << n
        (0..27).each { |d| add(start + d.days, 100) }   # $100 spent every day, the 1st to the 28th
        add(start + (pay_day - 1).days, -2800)          # pay on a different day each month
      end
      add(@this_month + 24.days, 1)                     # last import: the 25th
      next_month = @this_month >> 1

      result = @fn.call("account" => @account.name, "through_month" => next_month.strftime("%Y-%m"))
      rest_out = 100 * [ (@this_month.end_of_month.day.clamp(..28) - 25), 0 ].max
      low = Money.new(@account.balance - rest_out - 2000, "USD").format # end of the 20th, the day before pay

      # 10 Dec retest (hl-2): the first month's low came with no date. Each
      # month's low names its day.
      assert_equal "#{low} on about #{(next_month + 19.days).strftime('%-d %b %Y')}", result[:months].last[:lowest_in_month]
      result[:months].each { |row| assert_match(/ on about \d{1,2} \w{3} \d{4}\z/, row[:lowest_in_month]) }
      assert_includes result[:lowest_balance], low
      assert_includes result[:lowest_balance], (next_month + 19.days).strftime("%-d %b %Y")
    end
  end

  # 9 Dec retest of 0.7.7-hl-1: the low-point date had a balance that did not
  # match the month-end in the same answer. The low comes from the real days
  # of a base month; the month-end is the mean. The sentence gives both.
  test "a low point inside a month comes with that month's end balance" do
    travel_to(@this_month + 25.days) do
      [ 3, 2, 1 ].each do |n|
        add((@this_month << n) + 4.days, 3000)    # bills on the 5th
        add((@this_month << n) + 19.days, -3000)  # pay on the 20th
      end
      add(@this_month + 24.days, 1)
      next_month = @this_month >> 1

      result = @fn.call("account" => @account.name, "through_month" => next_month.strftime("%Y-%m"))

      assert_includes result[:lowest_balance], "#{next_month.strftime('%b %Y')} ends at #{result[:months].last[:end_balance]}"
    end
  end

  # 9 Dec retest: "about 30 Mar", thousands below the March month-end, with
  # pay mid-month. A base month whose pay came early (in the month before)
  # has no money in, so its "dip" ran to its last day. Only a dip before money
  # in of the same base month is between paydays.
  test "a base month with no money in gives no low point at its end" do
    travel_to(@this_month + 25.days) do
      [ 3, 2, 1 ].each do |n|
        start = @this_month << n
        (0..27).each { |d| add(start + d.days, 100) } # $100 a day, the 1st to the 28th
      end
      add((@this_month << 3) + 14.days, -3000)        # pay on the 15th
      add((@this_month << 2) + 14.days, -3000)        # pay on the 15th
      add((@this_month << 2) + 27.days, -3000)        # next month's pay came early, on the 28th
      add(@this_month + 24.days, 1)
      next_month = @this_month >> 1

      result = @fn.call("account" => @account.name, "through_month" => next_month.strftime("%Y-%m"))

      assert_includes result[:lowest_balance], "on about 14 " # end of the day before pay
      assert_not_includes result[:lowest_balance], "on about 28 "
    end
  end

  # The same shape from a move between two of the user's own cash accounts:
  # with both legs in the projection, out came before in on the same day.
  test "a move between two projected cash accounts is no low point" do
    other = accounts(:connected)
    other.entries.where(date: (@this_month << 3)..).destroy_all
    travel_to(@this_month + 25.days) do
      [ 3, 2, 1 ].each do |n|
        start = @this_month << n
        (0..27).each { |d| add(start + d.days, 100) }
        add(start + 14.days, -3000)                                   # pay on the 15th
      end
      move_day = (@this_month << 1) + 27.days
      add(move_day, 4000, kind: "funds_movement")                     # out of checking on the 28th
      other.entries.create!(name: "Synthetic move in", date: move_day, amount: -4000, currency: "USD",
                            entryable: Transaction.new(kind: "funds_movement"))
      add(@this_month + 24.days, 1)
      other.entries.create!(name: "Synthetic row", date: @this_month + 24.days, amount: 1, currency: "USD", entryable: Transaction.new)
      next_month = @this_month >> 1

      result = @fn.call("through_month" => next_month.strftime("%Y-%m"))

      assert_includes result[:accounts], other.name
      assert_includes result[:lowest_balance], "on about 14 " # end of the day before pay
      assert_not_includes result[:lowest_balance], "on about 28 "
    end
  end

  # One base month with a large late payment and a small refund after it: the
  # low took the full payment, the month-end a third of it.
  # 10 Dec real-data retest (hl-2): the worst dip sat near the end of the last
  # base month, where large payments and a larger inflow from an account
  # outside the projection fall on the same day. The payments were taken
  # before the inflow, so the day looked like a dip that the balance never had.
  test "payments and a larger inflow on the same day are no low point" do
    travel_to(@this_month + 25.days) do
      [ 3, 2, 1 ].each do |n|
        start = @this_month << n
        (0..27).each { |d| add(start + d.days, 100) }
        add(start + 14.days, -3000)                  # pay on the 15th
      end
      big_day = (@this_month << 1) + 27.days
      add(big_day, 5000)                             # large payments on the 28th
      add(big_day, -6000)                            # a larger inflow, same day, no pair in the projection
      add(@this_month + 24.days, 1)
      next_month = @this_month >> 1

      result = @fn.call("account" => @account.name, "through_month" => next_month.strftime("%Y-%m"))

      assert_includes result[:lowest_balance], "on about 14 " # end of the day before pay
      assert_not_includes result[:lowest_balance], "on about 28 "
    end
  end

  test "one base month's late payment does not make a low far below the month-end" do
    travel_to(@this_month + 25.days) do
      [ 3, 2, 1 ].each do |n|
        start = @this_month << n
        (0..27).each { |d| add(start + d.days, 100) }
        add(start + 14.days, -3000)
      end
      add((@this_month << 1) + 26.days, 4000)                         # a one-month payment on the 27th
      add((@this_month << 1) + 27.days, -10)                          # a small refund on the 28th
      add(@this_month + 24.days, 1)
      next_month = @this_month >> 1

      result = @fn.call("account" => @account.name, "through_month" => next_month.strftime("%Y-%m"))

      assert_not_includes result[:lowest_balance], "on about 27 "
    end
  end

  test "a low point at a month-end gives no second end balance" do
    travel_to(@this_month + 25.days) do
      [ 3, 2, 1 ].each { |n| add((@this_month << n) + 9.days, 500) } # only money out
      add(@this_month + 24.days, 1)

      result = @fn.call("account" => @account.name, "through_month" => (@this_month >> 1).strftime("%Y-%m"))

      assert_not_includes result[:lowest_balance], "ends at"
    end
  end
end
