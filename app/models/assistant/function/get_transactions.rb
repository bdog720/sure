class Assistant::Function::GetTransactions < Assistant::Function
  class << self
    def default_page_size
      50
    end

    def name
      "get_transactions"
    end

    def description
      <<~INSTRUCTIONS
        Use this to search user's transactions by using various optional filters.

        This function is great for things like:
        - Finding specific transactions
        - Getting basic stats about a small group of transactions

        This function is not great for:
        - Large time periods (use the get_income_statement function for this)

        Filters take exact names: use the values returned by get_accounts,
        get_categories, get_merchants, and get_tags when unsure. Use a small
        page_size when you only need a few rows.

        Spending questions (largest expenses, what we pay each month, which
        payments repeat): pass counted_in_reports: true. It returns the rows
        that reports and budgets count: it keeps loan repayments and drops
        rows excluded from reports and moves between the user's own accounts.
        Each row has counted_in_reports. For "largest" or "biggest" rows pass
        sort_by: "amount" (largest first), or you see only the latest rows.
        Largest expenses: { counted_in_reports: true, types: ["expense"], sort_by: "amount" }
        A row with pending_transfer is one side of a transfer Sure matched;
        the user has not confirmed it. Tell the user to confirm it in Sure,
        and do not suggest a category for it.
        An uncategorised row with earlier_category: earlier transactions with
        the same name or merchant have that category. Suggest it first.
        If earlier_category starts with "none", there is no such history.
        For one month or period, pass start_date and end_date; a result
        with dates spans more than one month.

        Reading a row:

        - `amount` is always POSITIVE. The direction is in `classification`
          ("income" or "expense"). Summing `amount` without reading
          `classification` gives a wrong total.
        - `kind` distinguishes a real expense ("standard") from money moving
          between the user's own accounts ("funds_movement", "cc_payment",
          "loan_payment", "investment_contribution") and from a one-off
          ("one_time"). Use it before attributing spend to a category.
        - `transfer_account` names the account on the other side of a transfer.
        - `pending` and `excluded` appear only when true; an absent key means
          false. A pending row may still change amount or disappear.
        - `clean_name` is the raw bank label with its prefixes, embedded dates
          and card numbers removed ("CB 02/09 CARREFOUR MARKET" becomes
          "CARREFOUR MARKET"). It appears only when it differs from `name`.
          Group by it when `merchant` is null.
        - `rail` is how the money moved ("card", "direct_debit", "transfer",
          "withdrawal", "cheque", "fee", "loan_payment", "refund"), read from
          the label. `rail: "refund"` is the only signal that an inflow is money
          coming back rather than earnings, since Sure stores no refund link.
        - `operation_date` is the date printed in the bank label, present only
          when it differs from `date`. `date` is whatever the provider supplied
          and is often the settlement date, so use `operation_date` when the
          user asks when a payment was actually made.

        Note: `total_income` and `total_expenses` are computed over the whole
        filtered set and exclude tax-advantaged accounts, so they do not always
        equal the sum of the rows on this page.

        Note on pagination:

        This function can be paginated.  You can expect the following properties in the response:

        - `total_pages`: The total number of pages of results
        - `page`: The current page of results
        - `page_size`: The number of results per page (defaults to #{default_page_size})
        - `total_results`: The total number of results for the given filters
        - `total_income`: The total income for the given filters
        - `total_expenses`: The total expenses for the given filters
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: [],
      properties: {
        page: {
          type: "integer",
          minimum: 1,
          description: "Page number (defaults to 1)"
        },
        page_size: {
          type: "integer",
          minimum: 1,
          maximum: MAX_PAGE_SIZE,
          description: "Results per page (defaults to #{self.class.default_page_size}); use small values to save tokens"
        },
        order: {
          type: "string",
          enum: [ "asc", "desc" ],
          description: "Sort direction (defaults to desc)"
        },
        sort_by: {
          type: "string",
          enum: [ "date", "amount" ],
          description: "Sort by date (default) or by absolute amount"
        },
        search: {
          type: "string",
          description: "Search for transactions by name"
        },
        amount: {
          type: "string",
          description: "Amount for transactions (must be used with amount_operator)"
        },
        amount_operator: {
          type: "string",
          description: "Operator for amount (must be used with amount)",
          enum: [ "equal", "less", "greater" ]
        },
        start_date: {
          type: "string",
          description: "Start date for transactions in YYYY-MM-DD format"
        },
        end_date: {
          type: "string",
          description: "End date for transactions in YYYY-MM-DD format"
        },
        counted_in_reports: {
          type: "boolean",
          description: "true: only rows that reports and budgets count as income or spending (keeps loan repayments, drops excluded rows and own-account moves)"
        },
        types: {
          type: "array",
          description: "Filter by kind; [\"income\", \"expense\"] excludes transfers between the user's own accounts",
          items: { enum: [ "income", "expense", "transfer" ] },
          minItems: 1,
          uniqueItems: true
        },
        statuses: {
          type: "array",
          description: "Filter by status",
          items: { enum: [ "pending", "confirmed" ] },
          minItems: 1,
          uniqueItems: true
        },
        account_ids: {
          type: "array",
          description: "Filter by account UUIDs as returned by get_accounts",
          items: { type: "string" },
          minItems: 1,
          uniqueItems: true
        },
        accounts: {
          type: "array",
          description: "Filter by exact account names as returned by get_accounts",
          items: { type: "string" },
          minItems: 1,
          uniqueItems: true
        },
        categories: {
          type: "array",
          description: "Filter by exact category names as returned by get_categories (\"Uncategorized\" is accepted)",
          items: { type: "string" },
          minItems: 1,
          uniqueItems: true
        },
        merchants: {
          type: "array",
          description: "Filter by exact merchant names as returned by get_merchants",
          items: { type: "string" },
          minItems: 1,
          uniqueItems: true
        },
        tags: {
          type: "array",
          description: "Filter by exact tag names as returned by get_tags",
          items: { type: "string" },
          minItems: 1,
          uniqueItems: true
        }
      }
    )
  end

  ARRAY_PARAMS = %w[types statuses account_ids accounts categories merchants tags].freeze

  def call(params = {})
    params = with_array_params(params)
    search_params = params.except("order", "page", "page_size", "sort_by", "counted_in_reports")
    counted_only = ActiveModel::Type::Boolean.new.cast(params["counted_in_reports"])
    # The types filter drops every transfer kind, loan repayments too, so in the
    # reporting view it becomes a plain direction filter (see apply_direction).
    direction_types = counted_only ? search_params.delete("types") : nil
    search_params["status"] = search_params.delete("statuses") if search_params.key?("statuses")

    # The categories filter now matches Category::UNCATEGORIZED_FILTER_VALUE, a stable
    # sentinel, rather than the localized display name. params_schema still documents
    # (and the AI still passes) the literal "Uncategorized", so translate it here --
    # unless the family has a real category with that exact name, which takes priority
    # (get_categories never lists the synthetic option, so a real category by that
    # name is what the AI actually meant).
    if search_params["categories"].present?
      uncategorized_aliases = [ "Uncategorized", Category.uncategorized_name ].uniq
      real_names_matching_alias = family.categories.where(name: uncategorized_aliases).pluck(:name)
      search_params["categories"] = search_params["categories"].map do |name|
        next name if real_names_matching_alias.include?(name)
        uncategorized_aliases.include?(name) ? Category::UNCATEGORIZED_FILTER_VALUE : name
      end
    end

    accessible_account_ids = user.accessible_accounts.visible.pluck(:id)

    search = Transaction::Search.new(
      family,
      filters: search_params,
      accessible_account_ids: accessible_account_ids
    )
    transactions_query = search.transactions_scope
    if counted_only
      transactions_query = self.class.counted_in_reports(transactions_query)
      transactions_query = apply_direction(transactions_query, direction_types)
    end
    pagy_query = ordered(transactions_query, params)

    # By default, we give a small page size to force the AI to use filters effectively and save on tokens
    page_size = resolved_page_size(params)
    pagy = Pagy.new(count: pagy_query.count, page: resolved_page(params), limit: page_size)
    paginated_transactions = pagy_query.includes(
      { entry: :account },
      :category, :merchant, :tags,
      transfer_as_outflow: { inflow_transaction: { entry: :account } },
      transfer_as_inflow: { outflow_transaction: { entry: :account } }
    ).offset(pagy.offset).limit(pagy.limit)

    totals = counted_only ? counted_totals(transactions_query) : search.totals

    earlier = earlier_categories(paginated_transactions)
    normalized_transactions = paginated_transactions.map do |txn|
      entry = txn.entry
      row = {
        id: txn.id,
        entry_id: entry.id,
        name: entry.name,
        date: entry.date,
        amount: entry.amount.abs,
        currency: entry.currency,
        formatted_amount: entry.amount_money.abs.format,
        classification: entry.amount < 0 ? "income" : "expense",
        account: entry.account.name,
        notes: entry.notes,
        category: txn.category&.name,
        merchant: txn.merchant&.name,
        tags: txn.tags.map(&:name),
        is_transfer: txn.transfer?,
        kind: txn.kind,
        counted_in_reports: self.class.counted_in_reports?(txn)
      }.merge(pending_transfer_for(txn)).merge(earlier_category_for(txn, earlier))

      # Sparse by design: these are false on the large majority of rows, and a
      # `"pending": false` on every line of a 50-row page is pure token cost.
      # The tool description tells the caller that an absent key means false.
      row[:pending] = true if txn.pending?
      row[:excluded] = true if entry.excluded?

      # A transfer's two legs can sit on either side of a sharing boundary: the
      # visible leg is legitimately in this result, but naming the account on
      # the other end would disclose an account this user cannot reach. The key
      # is then left out rather than blanked, matching the sparse convention.
      counterparty = transfer_counterparty_account(txn)
      row[:transfer_account] = counterparty.name if counterparty && accessible_account_ids.include?(counterparty.id)

      apply_label_hints(row, entry)

      row
    end

    dates_note(params, transactions_query, pagy.count).merge(pending_transfer_note(normalized_transactions)).merge(
      transactions: normalized_transactions,
      total_results: pagy.count,
      page: pagy.page,
      page_size: page_size,
      total_pages: pagy.pages,
      total_income: totals.income_money.format,
      total_expenses: totals.expense_money.format
    )
  end

  # A matched transfer stays "pending" (kind standard, counted as spending) until the
  # user confirms it; the model guessed categories for both legs.
  def pending_transfer_for(txn)
    transfer = txn.transfer_as_outflow || txn.transfer_as_inflow
    return {} unless transfer&.status == "pending"

    other = transfer.outflow_transaction_id == txn.id ? transfer.inflow_transaction : transfer.outflow_transaction
    other_account = other.entry.account.name
    { pending_transfer: { other_account: other_account,
                          status: "suggested by Sure, not confirmed",
                          hint: "Tell the user that Sure matched this with a transaction in #{other_account} as a transfer between their own accounts, and that they confirm it in Sure on the transaction. Until they confirm it, it counts as spending. Do not suggest a category." } }
  end

  EARLIER_CATEGORY_LOOKBACK = 1.year
  EARLIER_CATEGORY_HISTORY_LIMIT = 5000
  EARLIER_CATEGORY_MIN_ROWS = 3
  EARLIER_CATEGORY_MIN_SHARE = 0.7
  # Bank words that say how money moved, not who was paid.
  PAYEE_STOPWORDS = %w[from to the and for payment transfer direct debit credit card purchase eftpos visa
                       mastercard pos ref osko bpay online pty ltd aus int fee value date tap pay].to_set.freeze

  # The words that name the payee: whole letter-only tokens of 3 or more letters,
  # without bank words. Bank exports add a new prefix and reference code to each
  # row ("From Zz Wombat Playhouse E - Rf.x1y2"), so whole names rarely repeat.
  def self.payee_words(name)
    name.to_s.downcase.split(/[^a-z0-9]+/).select { |word| word.match?(/\A[a-z]{3,}\z/) && PAYEE_STOPWORDS.exclude?(word) }.to_set
  end

  # The model guessed a category from the payee text alone, also for a payee
  # the family has categorised many times before.
  def earlier_categories(transactions)
    open_rows = transactions.select { |txn| txn.category_id.nil? && !txn.transfer? }
    return {} if open_rows.empty?

    history = family.transactions.joins(:entry, :category)
      .where(entries: { account_id: user.accessible_accounts.visible.select(:id), date: (Date.current - EARLIER_CATEGORY_LOOKBACK).. })
      .order("entries.date DESC").limit(EARLIER_CATEGORY_HISTORY_LIMIT)
      .pluck("entries.name", "transactions.merchant_id", "categories.name")
      .map { |name, merchant, category| [ self.class.payee_words(name), merchant, category ] }

    open_rows.each_with_object({}) do |txn, found|
      words = self.class.payee_words(txn.entry.name)
      needed = [ words.size, 2 ].min
      matches = history.select do |history_words, merchant, _category|
        (txn.merchant_id.present? && merchant == txn.merchant_id) || (needed.positive? && (words & history_words).size >= needed)
      end
      best = matches.map(&:last).tally.max_by { |_category, count| count }
      # A weak or mixed match reached the user as "based on your history".
      next unless best && best.last >= EARLIER_CATEGORY_MIN_ROWS && best.last >= matches.size * EARLIER_CATEGORY_MIN_SHARE

      found[txn.id] = [ best.first, best.last, matches.size ]
    end
  end

  # Next to a row with an earlier category, the model said "based on your
  # earlier transactions" also for a one-off payee with no history.
  NO_EARLIER_CATEGORY = "none: no clear earlier category for this payee; do not say that a category is based on history or earlier transactions".freeze

  def earlier_category_for(txn, earlier)
    best = earlier[txn.id]
    return {} if best.nil? && (txn.category_id.present? || txn.transfer? || pending_transfer_for(txn).present?)
    return { earlier_category: NO_EARLIER_CATEGORY } unless best

    name, times, of = best
    { earlier_category: { name: name, times: times, of: of, from: "earlier transactions from the same payee or merchant" } }
  end

  # With no start_date the model listed rows from earlier months as this
  # month's, or missed this month's rows among them.
  def dates_note(params, query, total)
    return {} if params["start_date"].present? || total.zero?

    first, last = query.reorder(nil).pick(Arel.sql("MIN(entries.date)"), Arel.sql("MAX(entries.date)"))
    return {} if first.nil? || first.beginning_of_month == last.beginning_of_month

    this_month = Date.current.strftime("%b %Y")
    in_month = query.reorder(nil).where(entries: { date: Date.current.beginning_of_month.. }).count
    { dates: "No start_date given: these #{total} rows run from #{first.strftime('%b %Y')} to #{last.strftime('%b %Y')}; "              "#{in_month} of the #{total} rows are in #{this_month}. For one month, call again with start_date and end_date." }
  end

  def pending_transfer_note(rows)
    count = rows.count { |row| row.key?(:pending_transfer) }
    return {} if count.zero?

    { pending_transfers: "#{count} rows are in transfers Sure matched that the user has not confirmed. Tell the user to confirm them in Sure; until then they count as spending." }
  end

  # The rule the income statement and budgets use (IncomeStatement::Totals):
  # not excluded, not a budget-excluded kind, on an account in reports.
  # Loan repayments are a transfer kind but still count (cash view).
  def self.counted_in_reports(query)
    query.where(entries: { excluded: false })
      .where.not(transactions: { kind: Transaction::BUDGET_EXCLUDED_KINDS })
      .where(accounts: { exclude_from_reports: false })
  end

  def self.counted_in_reports?(txn)
    !txn.entry.excluded? && Transaction::BUDGET_EXCLUDED_KINDS.exclude?(txn.kind) &&
      !txn.entry.account.exclude_from_reports?
  end

  private
    # Raw bank labels ("CB 02/09 CARREFOUR MARKET") are what most rows carry
    # when no merchant was ever detected, and they defeat both grouping and
    # categorization. The cleaned form is emitted only when it actually differs,
    # so a user-written name costs nothing.
    #
    # operation_date is emitted only when it disagrees with the stored date. The
    # two differ exactly when the provider recorded a settlement date while the
    # card was used earlier, which is the gap that makes fee timing impossible
    # to explain from `date` alone.
    def apply_label_hints(row, entry)
      label = Transaction::LabelNormalizer.normalize(entry.name, on: entry.date, region: family.country)

      row[:clean_name] = label.name if label.normalized?(entry.name)
      row[:rail] = label.rail if label.rail
      row[:operation_date] = label.operation_date if label.operation_date && label.operation_date != entry.date

      row
    end

    # The transfer pair is already preloaded for both directions (see the
    # `includes` above), so naming the other side costs no extra query. Without
    # it an assistant sees `is_transfer: true` and cannot tell a card payment
    # from a move into savings.
    def transfer_counterparty_account(txn)
      transfer = txn.transfer
      return nil unless transfer

      other = transfer.inflow_transaction_id == txn.id ? transfer.outflow_transaction : transfer.inflow_transaction
      other&.entry&.account
    end

    CountedTotals = Data.define(:income_money, :expense_money)

    def counted_totals(query)
      tax_advantaged_ids = family.tax_advantaged_account_ids
      query = query.where.not(accounts: { id: tax_advantaged_ids }) if tax_advantaged_ids.present?

      row = query.unscope(:order)
        .joins(ActiveRecord::Base.sanitize_sql_array([
          "LEFT JOIN exchange_rates er ON (er.date = entries.date AND er.from_currency = entries.currency AND er.to_currency = ?)",
          family.currency
        ]))
        .pick(
          Arel.sql("COALESCE(SUM(CASE WHEN entries.amount >= 0 THEN ABS(entries.amount * COALESCE(er.rate, 1)) ELSE 0 END), 0)"),
          Arel.sql("COALESCE(SUM(CASE WHEN entries.amount < 0 THEN ABS(entries.amount * COALESCE(er.rate, 1)) ELSE 0 END), 0)")
        )

      CountedTotals.new(
        income_money: Money.new(row[1], family.currency),
        expense_money: Money.new(row[0], family.currency)
      )
    end

    # Small models sometimes send an array as a JSON string ("[\"expense\"]").
    def with_array_params(params)
      params.to_h.each_with_object({}) do |(key, value), result|
        result[key] = if ARRAY_PARAMS.include?(key) && value.is_a?(String) && value.strip.start_with?("[")
          JSON.parse(value) rescue value
        else
          value
        end
      end
    end

    def apply_direction(query, types)
      types = Array(types) & %w[income expense]
      return query unless types.size == 1

      types == [ "expense" ] ? query.where("entries.amount >= 0") : query.where("entries.amount < 0")
    end

    def ordered(query, params)
      if params["sort_by"] == "amount"
        # Fully literal order strings; nothing user-provided reaches Arel.sql
        if params["order"] == "asc"
          query.order(Arel.sql("ABS(entries.amount) ASC"), Arel.sql("entries.date DESC"))
        else
          query.order(Arel.sql("ABS(entries.amount) DESC"), Arel.sql("entries.date DESC"))
        end
      else
        params["order"] == "asc" ? query.chronological : query.reverse_chronological
      end
    end
end
