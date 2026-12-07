defmodule Conductor.OpenCode.FeedTest do
  use ExUnit.Case, async: true
  alias Conductor.OpenCode.Feed

  # Real messages from opencode 2.4, oldest first.
  @messages "test/support/opencode_messages.json" |> File.read!() |> JSON.decode!()

  test "reads the last answer and how the execution ended" do
    assert Feed.last_answer(@messages) == "OK"
    assert Feed.outcome(@messages) == :succeeded
    refute Feed.interrupted?(@messages)

    working = Enum.drop(@messages, -1)
    assert Feed.outcome(working) == :unknown
    assert Feed.interrupted?(working)

    failed =
      working ++ [%{"type" => "idle", "outcome" => "failed", "error" => %{"message" => "429"}}]

    assert Feed.outcome(failed) == {:failed, "429"}

    assert Feed.outcome(working ++ [%{"type" => "idle", "outcome" => "interrupted"}]) ==
             :interrupted

    # The answer of an earlier turn does not end the turn after it.
    resumed =
      @messages ++
        [
          %{"type" => "user", "text" => "Rename the function"},
          %{"type" => "assistant", "finish" => "stop", "content" => []},
          %{"type" => "idle", "outcome" => "succeeded"}
        ]

    assert Feed.last_answer(resumed) == nil
  end

  test "reads the last answer of the last execution only, its text parts as lines" do
    answer = fn texts ->
      %{
        "type" => "assistant",
        "finish" => "stop",
        "content" => for(text <- texts, do: %{"type" => "text", "text" => text})
      }
    end

    idle = %{"type" => "idle", "outcome" => "succeeded"}

    # An execution the agent started itself (subagents woke it) that ends without text has no answer: the one
    # before its start does not decide it.
    woken =
      [%{"type" => "user", "text" => "Go"}, answer.(["Started the subtasks.\n\nDONE"]), idle] ++
        [%{"type" => "assistant", "finish" => "stop", "content" => []}, idle]

    assert Feed.last_answer(woken) == nil

    text = Feed.last_answer([answer.(["Pushed the branch.", "DONE"]), idle])
    assert Feed.parse_verdict(text) == %{outcome: "completed", error: nil}
  end

  test "drops provider-native data from messages and their parts" do
    message = %{
      "type" => "assistant",
      "native" => %{"x" => 1},
      "content" => [%{"type" => "reasoning", "text" => "hm", "native" => %{"signature" => "s"}}]
    }

    assert Feed.clean(message) == %{
             "type" => "assistant",
             "content" => [%{"type" => "reasoning", "text" => "hm"}]
           }
  end

  test "parses the verdict from the last DONE or FAILED line" do
    assert Feed.parse_verdict("All good.\n\n**DONE**") == %{outcome: "completed", error: nil}

    assert Feed.parse_verdict("FAILED: tests do not pass") == %{
             outcome: "failed",
             error: "tests do not pass"
           }

    assert Feed.parse_verdict("DONE\nFAILED") == %{
             outcome: "failed",
             error: "the agent reported a failure"
           }

    assert Feed.parse_verdict("Shall I go on?") == nil
  end

  test "renders forms and replies as text" do
    form = %{
      "fields" => [
        %{
          "key" => "db",
          "title" => "Which database?",
          "options" => [
            %{"label" => "Postgres", "description" => "the usual"},
            %{"label" => "SQLite"}
          ]
        },
        %{"key" => "tags", "title" => "Tags"},
        %{"key" => "sure", "title" => "Sure?"}
      ]
    }

    assert Feed.form_text(form) ==
             "Which database?\n- Postgres: the usual\n- SQLite\n\nTags\n\nSure?"

    assert Feed.reply_text(form, %{"db" => "Postgres", "tags" => ["a", "b"], "sure" => true}) ==
             "Which database?: Postgres\nTags: a, b\nSure?: yes"
  end
end
