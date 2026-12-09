require "test_helper"

class AssistantConfigurableTest < ActiveSupport::TestCase
  test "returns dashboard configuration by default" do
    chat = chats(:one)

    config = Assistant.config_for(chat)

    assert_not_empty config[:functions]
    assert_includes config[:instructions], "You help users understand their financial data"
  end

  test "returns intro configuration without functions" do
    chat = chats(:intro)

    config = Assistant.config_for(chat)

    assert_equal [], config[:functions]
    assert_includes config[:instructions], "stage of life"
  end

  test "instructions start with the byte-stable static block and end with session context" do
    chat = chats(:one)

    instructions = Assistant.config_for(chat)[:instructions]

    assert instructions.start_with?(Assistant::Configurable::STATIC_INSTRUCTIONS)
    assert_operator instructions.index("## Session context"), :>, instructions.index("### Rules about financial advice")
    assert_includes instructions, "Today's date: #{Date.current}"
  end

  test "a family's chat_system override replaces the static block but keeps session context" do
    chat = chats(:one)
    chat.user.family.update!(ai_prompt_chat_system: "CUSTOM IDENTITY")

    instructions = Assistant.config_for(chat)[:instructions]

    assert instructions.start_with?("CUSTOM IDENTITY")
    assert_not_includes instructions, "You help users understand their financial data"
    assert_includes instructions, "## Session context"
    assert_includes instructions, "Today's date: #{Date.current}"
  end

  test "session context lists accounts and categories for a typical family" do
    chat = chats(:one)
    family = chat.user.family

    # The roster only itemizes when the model's context window is comfortable
    Setting.stubs(:llm_context_window).returns(128_000)

    instructions = Assistant.config_for(chat)[:instructions]

    visible_account = chat.user.accessible_accounts.visible.first

    assert_includes instructions, "### Accounts"
    assert_includes instructions, visible_account.name
    assert_includes instructions, "### Categories"
    assert_includes instructions, family.categories.first.name
    assert_includes instructions, "Uncategorized"
  end

  test "session context collapses to counts for large account rosters" do
    chat = chats(:one)
    user = chat.user

    Setting.stubs(:llm_context_window).returns(128_000)

    26.times do |i|
      user.family.accounts.create!(
        name: "Roster Account #{i}",
        balance: 100,
        currency: "USD",
        accountable: Depository.new
      )
    end

    instructions = Assistant.config_for(chat)[:instructions]

    assert_match(/\d+ accounts:/, instructions)
    assert_not_includes instructions, "Roster Account 1:"
  end

  test "session context collapses to counts on small context windows" do
    chat = chats(:one)

    Setting.stubs(:llm_context_window).returns(2048)

    instructions = Assistant.config_for(chat)[:instructions]

    assert_match(/\d+ accounts:/, instructions)
    assert_match(/\d+ categories\./, instructions)
  end
  # The tool caller returns {error:, hint:} instead of raising; without this
  # rule the model sees those results as opaque data and never self-corrects.
  test "instructions teach the model to follow tool error hints" do
    config = Assistant.config_for(chats(:one))

    assert_includes config[:instructions],
      %(If a tool result contains an "error" and a "hint", follow the hint and retry once)
  end

  # Function names are plumbing; a reply that says "I ran get_bill_audit"
  # reads like a stack trace, not an assistant.
  test "instructions forbid naming internal tools in responses" do
    config = Assistant.config_for(chats(:one))

    assert_includes config[:instructions],
      "Never mention internal tool or function names in your responses"
  end

  # Small local models get sums and averages wrong; the tools compute them.
  test "instructions tell the model to quote computed figures instead of doing arithmetic" do
    instructions = Assistant.config_for(chats(:one))[:instructions]

    assert_includes instructions, "Do not add, subtract, average or rank numbers yourself"
    assert_includes instructions, "monthly_summary"
  end

  test "instructions keep each figure with the label of its own block" do
    instructions = Assistant.config_for(chats(:one))[:instructions]

    assert_includes instructions, "Quote each figure with the label of the block it comes from"
    assert_includes instructions, "A normal month comes from typical_month; a budget comes from suggest_monthly_budget"
  end

  test "instructions take a budget and its total from the tool" do
    instructions = Assistant.config_for(chats(:one))[:instructions]

    assert_includes instructions, "For a budget suggestion, call suggest_monthly_budget"
  end

  test "instructions require the window behind every average and the data start" do
    instructions = Assistant.config_for(chats(:one))[:instructions]

    assert_includes instructions, "State the months behind every average"
    assert_includes instructions, "data_note"
  end

  test "instructions do not offer a write as the first next step" do
    instructions = Assistant.config_for(chats(:one))[:instructions]

    assert_includes instructions, "Offer to create or change data only when the user asks"
    assert_not_includes instructions, "Do NOT apologize or explain limitations"
  end

  test "instructions name the write offer the model must not end with" do
    instructions = Assistant.config_for(chats(:one))[:instructions]

    assert_includes instructions, "Do not end an answer with \"Would you like me to"
  end

  test "instructions compare a suggested budget with the one the user has" do
    instructions = Assistant.config_for(chats(:one))[:instructions]

    assert_includes instructions, "If it has existing_budget, say that the user already has a budget"
  end

  test "instructions name the budget lines with nothing spent yet this month" do
    instructions = Assistant.config_for(chats(:one))[:instructions]

    assert_includes instructions, "quote the not_spent_yet sentence word for word"
  end

  # 9 Dec retest of 0.7.7-hl-1: "Do not call such a line under budget" made the
  # answers drop the lines with nothing spent from "which used less than half".
  test "instructions keep the lines with nothing spent in the answer about less than half" do
    instructions = Assistant.config_for(chats(:one))[:instructions]

    assert_includes instructions, "quote each month's under_half_in_words sentence word for word"
    assert_not_includes instructions, "Do not call such a line under budget or on track."
  end
end
