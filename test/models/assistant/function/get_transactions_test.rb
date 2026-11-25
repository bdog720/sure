require "test_helper"

class Assistant::Function::GetTransactionsTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @transaction = transactions(:one)
    @function = Assistant::Function::GetTransactions.new(@user)
  end

  test "returns transaction ids and notes" do
    @transaction.entry.update!(notes: "Visible note")

    result = @function.call(
      "page" => 1,
      "order" => "asc",
      "search" => @transaction.entry.name
    )

    transaction = result[:transactions].find { |item| item[:id] == @transaction.id }

    assert_not_nil transaction
    assert_equal @transaction.entry.notes, transaction[:notes]
  end

  test "excludes transactions from inaccessible accounts" do
    hidden_entry = Entry.create!(
      account: accounts(:investment),
      name: "Private investment transaction",
      date: Date.current,
      amount: 100,
      currency: "USD",
      entryable: Transaction.new
    )
    hidden_entry.update!(notes: "Private note")

    result = Assistant::Function::GetTransactions.new(users(:family_member)).call(
      "page" => 1,
      "order" => "asc",
      "search" => hidden_entry.name
    )

    assert_empty result[:transactions]
  end

  test "translates the documented Uncategorized category alias to the filter sentinel" do
    uncategorized_entry = Entry.create!(
      account: accounts(:depository),
      name: "AI uncategorized lookup",
      date: Date.current,
      amount: 42,
      currency: "USD",
      entryable: Transaction.new
    )

    result = @function.call("categories" => [ "Uncategorized" ])
    result_ids = result[:transactions].map { |t| t[:id] }

    assert_includes result_ids, uncategorized_entry.entryable.id
  end

  test "a real category literally named Uncategorized takes priority over the alias translation" do
    family = @user.family
    lookalike_category = family.categories.create!(name: "Uncategorized", color: "#123456")

    lookalike_entry = Entry.create!(
      account: accounts(:depository),
      name: "AI lookalike category lookup",
      date: Date.current,
      amount: 42,
      currency: "USD",
      entryable: Transaction.new(category: lookalike_category)
    )

    truly_uncategorized_entry = Entry.create!(
      account: accounts(:depository),
      name: "AI truly uncategorized lookup",
      date: Date.current,
      amount: 42,
      currency: "USD",
      entryable: Transaction.new
    )

    result = @function.call("categories" => [ "Uncategorized" ])
    result_ids = result[:transactions].map { |t| t[:id] }

    assert_includes result_ids, lookalike_entry.entryable.id
    assert_not_includes result_ids, truly_uncategorized_entry.entryable.id
  end

  test "schema no longer inlines user data enums" do
    schema = @function.params_schema

    %i[accounts categories merchants tags].each do |key|
      items = schema[:properties][key][:items]

      assert_equal({ type: "string" }, items, "#{key} should be a plain string array")
    end
  end

  test "honors page_size" do
    result = @function.call("page_size" => 1)

    assert_equal 1, result[:page_size]
    assert_equal 1, result[:transactions].size
    assert result[:total_pages] > 1
  end

  test "sorts by absolute amount" do
    result = @function.call("sort_by" => "amount", "order" => "desc")

    amounts = result[:transactions].map { |t| t[:amount].abs }

    assert_equal amounts.sort.reverse, amounts
  end

  test "filters by type" do
    result = @function.call("types" => [ "income" ])

    assert result[:transactions].any?
    assert result[:transactions].all? { |t| t[:classification] == "income" }
  end

  test "filters by account_ids and ignores inaccessible ids" do
    accessible_account = @transaction.entry.account

    result = @function.call("account_ids" => [ accessible_account.id ])

    assert result[:transactions].any?
    assert result[:transactions].all? { |t| t[:account] == accessible_account.name }

    member_result = Assistant::Function::GetTransactions.new(users(:family_member)).call(
      "account_ids" => [ accounts(:investment).id ]
    )

    assert_empty member_result[:transactions]
  end

  test "reports kind and entry id on every row" do
    result = @function.call("search" => @transaction.entry.name)

    row = result[:transactions].find { |item| item[:id] == @transaction.id }

    assert_equal @transaction.kind, row[:kind]
    assert_equal @transaction.entry.id, row[:entry_id]
  end

  test "flags a pending transaction and stays silent on a settled one" do
    @transaction.update!(extra: { "simplefin" => { "pending" => true } })

    result = @function.call("search" => @transaction.entry.name)
    row = result[:transactions].find { |item| item[:id] == @transaction.id }

    assert_equal true, row[:pending]

    @transaction.update!(extra: {})
    settled = @function.call("search" => @transaction.entry.name)
      .fetch(:transactions).find { |item| item[:id] == @transaction.id }

    assert_not settled.key?(:pending), "an absent key must mean not pending"
  end

  test "names the account on the other side of a transfer" do
    outflow_entry = Entry.create!(
      account: accounts(:depository),
      name: "Transfer out",
      date: Date.current,
      amount: 250,
      currency: "USD",
      entryable: Transaction.new(kind: "funds_movement")
    )
    inflow_entry = Entry.create!(
      account: accounts(:credit_card),
      name: "Transfer in",
      date: Date.current,
      amount: -250,
      currency: "USD",
      entryable: Transaction.new(kind: "cc_payment")
    )
    Transfer.create!(
      inflow_transaction: inflow_entry.entryable,
      outflow_transaction: outflow_entry.entryable
    )

    result = @function.call("search" => "Transfer out")
    row = result[:transactions].find { |item| item[:id] == outflow_entry.entryable.id }

    assert_equal true, row[:is_transfer]
    assert_equal "funds_movement", row[:kind]
    assert_equal accounts(:credit_card).name, row[:transfer_account]
  end

  # The visible leg belongs in the result; the account on the far end does not
  # belong to this user and naming it would disclose it.
  test "hides the counterparty account when the far leg is inaccessible" do
    outflow_entry = Entry.create!(
      account: accounts(:depository),
      name: "Transfer to private account",
      date: Date.current,
      amount: 250,
      currency: "USD",
      entryable: Transaction.new(kind: "funds_movement")
    )
    inflow_entry = Entry.create!(
      account: accounts(:investment),
      name: "Transfer in",
      date: Date.current,
      amount: -250,
      currency: "USD",
      entryable: Transaction.new(kind: "funds_movement")
    )
    Transfer.create!(
      inflow_transaction: inflow_entry.entryable,
      outflow_transaction: outflow_entry.entryable
    )

    result = Assistant::Function::GetTransactions.new(users(:family_member)).call("search" => "Transfer to private account")
    row = result[:transactions].find { |item| item[:id] == outflow_entry.entryable.id }

    assert_not_nil row, "the leg on the shared account is still visible"
    assert_equal true, row[:is_transfer]
    assert_not row.key?(:transfer_account), "an inaccessible counterparty must not be named"
  end

  test "omits transfer_account on a plain transaction" do
    result = @function.call("search" => @transaction.entry.name)
    row = result[:transactions].find { |item| item[:id] == @transaction.id }

    assert_not row.key?(:transfer_account)
  end

  test "cleans a raw bank label and surfaces the rail and operation date" do
    @transaction.entry.update!(name: "CB 02/09 CARREFOUR MARKET", date: Date.new(2026, 9, 5))

    row = @function.call("search" => "CARREFOUR")
      .fetch(:transactions).find { |item| item[:id] == @transaction.id }

    assert_equal "CB 02/09 CARREFOUR MARKET", row[:name]
    assert_equal "CARREFOUR MARKET", row[:clean_name]
    assert_equal "card", row[:rail]
    assert_equal Date.new(2026, 9, 2), row[:operation_date]
  end

  test "omits clean_name, rail and operation_date on a user-written name" do
    @transaction.entry.update!(name: "Groceries")

    row = @function.call("search" => "Groceries")
      .fetch(:transactions).find { |item| item[:id] == @transaction.id }

    assert_not row.key?(:clean_name)
    assert_not row.key?(:rail)
    assert_not row.key?(:operation_date)
  end

  test "omits operation_date when it matches the stored date" do
    @transaction.entry.update!(name: "CB 05/09 FNAC", date: Date.new(2026, 9, 5))

    row = @function.call("search" => "FNAC")
      .fetch(:transactions).find { |item| item[:id] == @transaction.id }

    assert_equal "FNAC", row[:clean_name]
    assert_not row.key?(:operation_date), "no point repeating the date the row already carries"
  end

  # Reporting view: the same rows the income statement and budgets count.
  def create_reporting_rows
    day = Date.parse("2019-06-10")
    account = accounts(:depository)
    {
      counted: account.entries.create!(name: "Synthetic shop", date: day, amount: 61, currency: "USD",
                                       entryable: Transaction.new(kind: "standard")),
      excluded: account.entries.create!(name: "Synthetic excluded fee", date: day, amount: 83, currency: "USD",
                                        excluded: true, entryable: Transaction.new(kind: "standard")),
      loan_payment: account.entries.create!(name: "Synthetic loan repayment", date: day, amount: 147, currency: "USD",
                                            entryable: Transaction.new(kind: "loan_payment")),
      own_move: account.entries.create!(name: "Synthetic move to savings", date: day, amount: 29, currency: "USD",
                                        entryable: Transaction.new(kind: "funds_movement"))
    }
  end

  test "counted_in_reports keeps loan repayments and drops excluded rows and own-account moves" do
    rows = create_reporting_rows

    result = @function.call("start_date" => "2019-06-10", "end_date" => "2019-06-10", "counted_in_reports" => true)
    ids = result[:transactions].map { |t| t[:id] }

    assert_includes ids, rows[:counted].entryable.id
    assert_includes ids, rows[:loan_payment].entryable.id
    assert_not_includes ids, rows[:excluded].entryable.id
    assert_not_includes ids, rows[:own_move].entryable.id
  end

  test "counted_in_reports with types expense still keeps loan repayments" do
    rows = create_reporting_rows

    result = @function.call("start_date" => "2019-06-10", "end_date" => "2019-06-10",
                            "counted_in_reports" => true, "types" => [ "expense" ])
    ids = result[:transactions].map { |t| t[:id] }

    assert_includes ids, rows[:loan_payment].entryable.id
    assert_includes ids, rows[:counted].entryable.id
  end

  test "array filters sent as a JSON string are read as arrays" do
    rows = create_reporting_rows
    income = accounts(:depository).entries.create!(name: "Synthetic pay", date: Date.parse("2019-06-10"), amount: -500,
                                                   currency: "USD", entryable: Transaction.new(kind: "standard"))

    result = @function.call("start_date" => "2019-06-10", "end_date" => "2019-06-10",
                            "counted_in_reports" => true, "types" => '["expense"]')
    ids = result[:transactions].map { |t| t[:id] }

    assert_includes ids, rows[:loan_payment].entryable.id
    assert_not_includes ids, income.entryable.id
  end

  test "counted_in_reports totals include loan repayments" do
    create_reporting_rows

    result = @function.call("start_date" => "2019-06-10", "end_date" => "2019-06-10", "counted_in_reports" => true)

    assert_equal Money.new(208, "USD").format, result[:total_expenses]
  end

  test "each row says whether reports count it" do
    rows = create_reporting_rows

    result = @function.call("start_date" => "2019-06-10", "end_date" => "2019-06-10")
    by_id = result[:transactions].index_by { |t| t[:id] }

    assert_equal true, by_id[rows[:counted].entryable.id][:counted_in_reports]
    assert_equal true, by_id[rows[:loan_payment].entryable.id][:counted_in_reports]
    assert_equal false, by_id[rows[:excluded].entryable.id][:counted_in_reports]
    assert_equal false, by_id[rows[:own_move].entryable.id][:counted_in_reports]
  end

  test "description steers spending questions to the reporting view and largest-first sorting" do
    description = Assistant::Function::GetTransactions.description

    assert_includes description, "counted_in_reports: true"
    assert_includes description, "sort_by: \"amount\""
    assert_includes description, 'Largest expenses: { counted_in_reports: true, types: ["expense"], sort_by: "amount" }'
  end

  test "a row in a pending transfer says so, so the model does not guess a category" do
    outflow = accounts(:depository).entries.create!(name: "Synthetic to spending", date: 3.days.ago.to_date, amount: 4321,
                                                    currency: "USD", entryable: Transaction.new(kind: "standard"))
    inflow = accounts(:credit_card).entries.create!(name: "Synthetic from offset", date: 3.days.ago.to_date, amount: -4321,
                                                    currency: "USD", entryable: Transaction.new(kind: "standard"))
    Transfer.create!(outflow_transaction: outflow.entryable, inflow_transaction: inflow.entryable, status: "pending")

    rows = @function.call("search" => "Synthetic")[:transactions]
    row = rows.find { |r| r[:name] == "Synthetic to spending" }

    assert_equal({ other_account: accounts(:credit_card).name,
                   status: "suggested by Sure, not confirmed",
                   hint: "Tell the user that Sure matched this with a transaction in #{accounts(:credit_card).name} as a transfer between their own accounts, and that they confirm it in Sure on the transaction. Until they confirm it, it counts as spending. Do not suggest a category." },
                 row[:pending_transfer])
    assert_nil row[:earlier_category]
    assert_includes Assistant::Function::GetTransactions.description, "pending_transfer"
  end

  test "an uncategorised row gets the category of earlier rows with the same name" do
    account = accounts(:depository)
    3.times do |i|
      account.entries.create!(name: "Synthetic Gumtree Childcare", date: 40.days.ago.to_date - (i * 7).days, amount: 80,
                              currency: "USD", entryable: Transaction.new(kind: "standard", category: categories(:food_and_drink)))
    end
    account.entries.create!(name: "SYNTHETIC GUMTREE CHILDCARE ", date: 2.days.ago.to_date, amount: 80,
                            currency: "USD", entryable: Transaction.new(kind: "standard"))

    row = @function.call("search" => "Gumtree")[:transactions].find { |r| r[:category].nil? }

    assert_equal({ name: categories(:food_and_drink).name, times: 3, of: 3,
                   from: "earlier transactions from the same payee or merchant" }, row[:earlier_category])
  end

  test "a categorised row gets no earlier category and an uncategorised row with no history gets none" do
    account = accounts(:depository)
    account.entries.create!(name: "Synthetic one-off stall", date: 2.days.ago.to_date, amount: 12,
                            currency: "USD", entryable: Transaction.new(kind: "standard"))
    account.entries.create!(name: "Synthetic known shop", date: 2.days.ago.to_date, amount: 12,
                            currency: "USD", entryable: Transaction.new(kind: "standard", category: categories(:food_and_drink)))

    rows = @function.call("search" => "Synthetic")[:transactions]

    assert_not rows.find { |r| r[:category].present? }.key?(:earlier_category)
    assert_equal Assistant::Function::GetTransactions::NO_EARLIER_CATEGORY, rows.find { |r| r[:category].nil? }[:earlier_category]
    assert_includes Assistant::Function::GetTransactions.description, "earlier_category"
  end

  test "earlier category ignores history in accounts the user cannot see" do
    member = users(:family_member)
    visible = member.accessible_accounts.visible.where.not(id: accounts(:investment).id).first
    assert_not member.accessible_accounts.exists?(accounts(:investment).id)
    2.times do |i|
      accounts(:investment).entries.create!(name: "Synthetic private payee", date: 30.days.ago.to_date - i.days, amount: 50,
                                            currency: "USD", entryable: Transaction.new(kind: "standard", category: categories(:food_and_drink)))
    end
    visible.entries.create!(name: "Synthetic private payee", date: 2.days.ago.to_date, amount: 50,
                            currency: "USD", entryable: Transaction.new(kind: "standard"))

    row = Assistant::Function::GetTransactions.new(member).call("search" => "private payee")[:transactions].first

    assert_equal Assistant::Function::GetTransactions::NO_EARLIER_CATEGORY, row[:earlier_category]
  end

  test "earlier category matches bank names that differ only by prefix and reference code" do
    account = accounts(:depository)
    %w[9f3a2c 4b7d1e 8c2f6a].each_with_index do |code, i|
      account.entries.create!(name: "From Synthetic Wombat Playhouse Early - #{code}", date: 30.days.ago.to_date - (i * 7).days, amount: 80,
                              currency: "USD", entryable: Transaction.new(kind: "standard", category: categories(:food_and_drink)))
    end
    account.entries.create!(name: "From Zz Synthetic Wombat Playhouse E - Rf.x1y2", date: 2.days.ago.to_date, amount: 80,
                            currency: "USD", entryable: Transaction.new(kind: "standard"))

    row = @function.call("search" => "Rf.x1y2")[:transactions].first

    assert_equal categories(:food_and_drink).name, row[:earlier_category][:name]
    assert_equal 3, row[:earlier_category][:times]
  end

  test "a result with rows in a pending transfer says so at the top" do
    outflow = accounts(:depository).entries.create!(name: "Synthetic to spending", date: 3.days.ago.to_date, amount: 4321,
                                                    currency: "USD", entryable: Transaction.new(kind: "standard"))
    inflow = accounts(:credit_card).entries.create!(name: "Synthetic from offset", date: 3.days.ago.to_date, amount: -4321,
                                                    currency: "USD", entryable: Transaction.new(kind: "standard"))
    Transfer.create!(outflow_transaction: outflow.entryable, inflow_transaction: inflow.entryable, status: "pending")

    result = @function.call("search" => "Synthetic")

    assert_equal :pending_transfers, result.keys.first
    assert_includes result[:pending_transfers], "2 rows"
    assert_includes result[:pending_transfers], "Tell the user to confirm"
    assert_not @function.call("search" => "no such row").key?(:pending_transfers)
  end

  test "earlier category needs a clear majority of at least 3 earlier rows" do
    account = accounts(:depository)
    [ categories(:food_and_drink), categories(:one), categories(:food_and_drink), categories(:one) ].each_with_index do |category, i|
      account.entries.create!(name: "Synthetic Corner Photo #{i}", date: 30.days.ago.to_date - i.days, amount: 20,
                              currency: "USD", entryable: Transaction.new(kind: "standard", category: category))
    end
    account.entries.create!(name: "Synthetic Corner Photo new", date: 2.days.ago.to_date, amount: 20,
                            currency: "USD", entryable: Transaction.new(kind: "standard"))
    2.times do |i|
      account.entries.create!(name: "Synthetic Rare Payee #{i}", date: 30.days.ago.to_date - i.days, amount: 20,
                              currency: "USD", entryable: Transaction.new(kind: "standard", category: categories(:food_and_drink)))
    end
    account.entries.create!(name: "Synthetic Rare Payee new", date: 2.days.ago.to_date, amount: 20,
                            currency: "USD", entryable: Transaction.new(kind: "standard"))

    rows = @function.call("search" => "new")[:transactions].select { |r| r[:category].nil? }

    assert_equal 2, rows.size
    assert rows.all? { |r| r[:earlier_category] == Assistant::Function::GetTransactions::NO_EARLIER_CATEGORY }
  end

  test "an uncategorised row with no clear history says it has none, so the model claims no history" do
    account = accounts(:depository)
    account.entries.create!(name: "Web Order Synthetic Ramen*5512", date: 2.days.ago.to_date, amount: 64,
                            currency: "USD", entryable: Transaction.new(kind: "standard"))

    row = @function.call("search" => "Ramen*5512")[:transactions].first

    assert_equal Assistant::Function::GetTransactions::NO_EARLIER_CATEGORY, row[:earlier_category]
    assert_includes row[:earlier_category], "do not say"
  end

  test "a categorised row and a row in a pending transfer get no earlier category value" do
    outflow = accounts(:depository).entries.create!(name: "Synthetic to spending", date: 3.days.ago.to_date, amount: 4321,
                                                    currency: "USD", entryable: Transaction.new(kind: "standard"))
    inflow = accounts(:credit_card).entries.create!(name: "Synthetic from offset", date: 3.days.ago.to_date, amount: -4321,
                                                    currency: "USD", entryable: Transaction.new(kind: "standard"))
    Transfer.create!(outflow_transaction: outflow.entryable, inflow_transaction: inflow.entryable, status: "pending")
    accounts(:depository).entries.create!(name: "Synthetic known shop", date: 2.days.ago.to_date, amount: 12,
                                          currency: "USD", entryable: Transaction.new(kind: "standard", category: categories(:food_and_drink)))

    rows = @function.call("search" => "Synthetic")[:transactions]

    assert rows.none? { |r| r.key?(:earlier_category) }
  end

  test "a call with no start date that spans more than one month says so at the top" do
    account = accounts(:depository)
    account.entries.create!(name: "Synthetic span old", date: Date.current.beginning_of_month - 3.months + 5.days, amount: 30,
                            currency: "USD", entryable: Transaction.new(kind: "standard"))
    account.entries.create!(name: "Synthetic span new", date: Date.current.beginning_of_month, amount: 30,
                            currency: "USD", entryable: Transaction.new(kind: "standard"))

    result = @function.call("search" => "Synthetic span")
    old_month = (Date.current.beginning_of_month - 3.months).strftime("%b %Y")

    assert_equal :dates, result.keys.first
    assert_includes result[:dates], "No start_date"
    assert_includes result[:dates], "from #{old_month} to #{Date.current.strftime('%b %Y')}"
    assert_includes result[:dates], "1 of the 2 rows are in #{Date.current.strftime('%b %Y')}"
  end

  test "a call with a start date, or with rows in one month only, has no dates note" do
    account = accounts(:depository)
    account.entries.create!(name: "Synthetic span new", date: Date.current.beginning_of_month, amount: 30,
                            currency: "USD", entryable: Transaction.new(kind: "standard"))
    account.entries.create!(name: "Synthetic span old", date: Date.current.beginning_of_month - 3.months, amount: 30,
                            currency: "USD", entryable: Transaction.new(kind: "standard"))

    assert_not @function.call("search" => "Synthetic span new").key?(:dates)
    assert_not @function.call("search" => "Synthetic span", "start_date" => (Date.current - 4.months).iso8601).key?(:dates)
  end
end
