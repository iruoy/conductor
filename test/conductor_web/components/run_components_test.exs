defmodule ConductorWeb.RunComponentsTest do
  use ExUnit.Case, async: true
  import ConductorWeb.RunComponents
  import Phoenix.LiveViewTest, only: [render_component: 2]

  # Real opencode messages: two turns, the first with glob, grep, read, edit and two shell calls (one fails).
  @messages "test/support/opencode_messages.json" |> File.read!() |> JSON.decode!()

  describe "tool boxes" do
    test "each scroll box is a named keyboard stop, and only output is hooked for scrolling" do
      for {attrs, labels} <- [
            {[name: "bash", args: %{"command" => "echo one\necho two"}, output: "one\ntwo"],
             ["bash tool call", "bash output"]},
            {[name: "write", args: %{"path" => "file", "content" => "contents"}],
             ["Written file content"]},
            {[name: "edit", args: %{"path" => "file"}, diff: "-1 old\n+1 new", output: "ok"],
             ["edit diff"]}
          ] do
        html = render_component(&tool/1, [id: "tool"] ++ attrs)
        blocks = find(html, "pre")
        assert Enum.count(blocks) == length(labels)

        for label <- labels do
          assert found?(html, "pre[tabindex='0'][role='group'][aria-label='#{label}']")
        end

        refute found?(html, "[role='region']")
        refute found?(html, "pre:not([data-tool-output])[phx-hook]")
      end
    end

    test "streaming and finished output keep one stable hooked box that LiveView patches" do
      for state <- [[streaming: true], [done: true, exit_code: 0]] do
        html =
          render_component(&tool/1, [id: "live-tool-t1", name: "bash", output: "a\nb"] ++ state)

        assert found?(
                 html,
                 "#live-tool-t1 > pre#live-tool-t1-output[data-tool-output][phx-hook='ToolOutputScroller']"
               )

        assert Enum.count(find(html, "[phx-hook]")) == 1
        refute found?(html, "[phx-update='ignore']")
      end
    end

    test "the hook mounts only once there is output and an id to hang it on" do
      refute found?(
               render_component(&tool/1, id: "t", name: "bash", streaming: true),
               "[phx-hook]"
             )

      html = render_component(&tool/1, name: "bash", output: "anonymous output")
      assert text(html, "pre[data-tool-output]") == "anonymous output"
      refute found?(html, "[phx-hook]")
    end

    test "transcript calls get distinct stable output ids" do
      html =
        show(
          answer("msg_a", [
            shell("t1", "echo one", "one", 0),
            shell("t2", "echo two", "two", 0)
          ])
        )

      assert found?(html, "pre#tool-t1-output[phx-hook='ToolOutputScroller']")
      assert found?(html, "pre#tool-t2-output[phx-hook='ToolOutputScroller']")
    end

    test "untrusted commands, file contents, output and diffs stay literal text" do
      literal = "\e[31m<script>literal & \"quoted\"</script>\e[0m\n[1m[30m[46m café 🐈"

      for {attrs, selector} <- [
            {[name: "bash", args: %{"command" => literal}, output: "ok"],
             "pre[aria-label='bash tool call']"},
            {[name: "write", args: %{"path" => "file", "content" => literal}, output: "ok"],
             "pre[aria-label='Written file content']"},
            {[name: "bash", output: literal, streaming: true], "#tool-output"}
          ] do
        html = render_component(&tool/1, [id: "tool"] ++ attrs)
        assert LazyHTML.text(find(html, selector)) == literal
        refute found?(html, selector <> " *")
        refute found?(html, "script")
      end

      svg = "<svg onload='alert(1)'> & café"
      html = render_component(&tool/1, id: "tool", name: "edit", diff: "-1 #{svg}\n+1 #{svg}")
      assert LazyHTML.text(find(html, "[data-diff] > .gd")) =~ svg
      assert LazyHTML.text(find(html, "[data-diff] > .gi")) =~ svg
      refute found?(html, "svg")
    end
  end

  describe "transcript" do
    test "only synthetic result envelopes are unwrapped and the body still uses safe Markdown" do
      count = "<background-result-count>1</background-result-count>"
      tag = ~s(<background-result kind="subagent" description="Test a > b">)

      result = %{
        "id" => "notice",
        "type" => "synthetic",
        "description" => "Test a > b",
        "metadata" => %{"state" => "failed"},
        "text" => """
        #{count}
        #{tag}
        **Failed** <script>alert(1)</script>
        </background-result>
        """
      }

      {[result_item], _} = transcript("ses", "head", events([result]))
      html = show(result_item)
      assert text(html, "#ev-ses-notice-result [data-row-text]") == "Test a > b"
      assert text(html, "summary [data-row-note]") =~ "Failed"
      assert text(html, "details strong") == "Failed"
      refute found?(html, "script")
      refute text(html, "details") =~ "background-result"

      assert {[], _} = transcript("ses", "head", events([%{result | "text" => count}]))

      literal = "<background-result>example</background-result>"
      prompt = Map.put(user(literal), "id", "prompt")
      {[item], _} = transcript("ses", "head", events([prompt]))
      assert text(show(item), "[data-from=issue] p") == literal
    end

    test "real messages: each finished turn folds into one item where its first answer was" do
      {items, state} = transcript("ses", "head", events(@messages))

      assert Enum.map(items, & &1.kind) == ~w(user work assistant user work assistant)
      assert Enum.map(items, & &1.id) == Enum.map([0, 1, 7, 9, 10, 11], &item_id("ses", mid(&1)))
      assert [%{from: "issue"}, work, _, %{from: "you"} | _] = items
      assert Enum.map(work.messages, & &1["id"]) == Enum.map(1..6, &mid/1)
      # From what the agent was told to when its answer completed.
      assert work.ms == msg(7)["time"]["completed"] - msg(0)["time"]["created"]
      assert state.turn == []
      assert Enum.all?(1..6, &MapSet.member?(state.folded, mid(&1)))
    end

    test "messages added one by one end up as transcript/3 shows them" do
      {items, _state} = transcript("ses", "head", events(@messages))

      {streamed, _state} =
        Enum.reduce(@messages, {[], transcript_state("ses", "head")}, fn message,
                                                                         {items, state} ->
          {:ok, state, ops} = add_entry(state, message["id"], message["type"], message)
          {apply_ops(items, ops), state}
        end)

      assert streamed == items
    end

    test "a turn in progress shows each answer; a known message changes where it is" do
      {:ok, state, _} = add_entry(transcript_state("ses", "head"), mid(0), "user", msg(0))

      {:ok, state, [{:insert, %{kind: "assistant"}}]} =
        add_entry(state, mid(1), "assistant", msg(1))

      {:ok, state, [{:insert, %{kind: "assistant"}}]} =
        add_entry(state, mid(2), "assistant", msg(2))

      assert Enum.map(state.turn, & &1["id"]) == [mid(1), mid(2)]

      # The same answer again is changed in place, and so is the prompt.
      {:ok, state, [{:insert, %{id: id}}]} = add_entry(state, mid(2), "assistant", msg(2))
      assert id == item_id("ses", mid(2))
      {:ok, state, [{:insert, %{kind: "user"}}]} = add_entry(state, mid(0), "user", msg(0))
      assert length(state.turn) == 2

      # The answer folds the turn: the later answers go, the first becomes the fold.
      {:ok, state, ops} = add_entry(state, mid(7), "assistant", msg(7))

      assert [
               {:delete, deleted},
               {:insert, %{kind: "work", id: work_id}},
               {:insert, %{kind: "assistant"}}
             ] = ops

      assert deleted == item_id("ses", mid(2))
      assert work_id == item_id("ses", mid(1))

      # A folded answer that changes cannot be put where it was: the transcript is read again.
      assert add_entry(state, mid(2), "assistant", msg(2)) == :reload
    end

    test "who a prompt is from, and what shows nothing" do
      head = transcript_state("ses", "head")
      sub = transcript_state("ses_s", "sub:Fix it")

      {:ok, head, [{:insert, %{from: "issue"}}]} = add_entry(head, "m1", "user", user("Go"))
      {:ok, _head, [{:insert, %{from: "you"}}]} = add_entry(head, "m2", "user", user("Tabs"))
      {:ok, sub, [{:insert, %{from: "head"}}]} = add_entry(sub, "m1", "user", user("Fix"))
      {:ok, sub, [{:insert, %{from: "head"}}]} = add_entry(sub, "m2", "user", user("More"))

      # A resume prompt is empty; an execution that went well, and kinds the page does not know, are no rows.
      assert {:ok, _, []} = add_entry(sub, "m3", "user", user(""))

      assert {:ok, _, []} =
               add_entry(sub, "m4", "idle", %{"type" => "idle", "outcome" => "succeeded"})

      assert {:ok, _, []} = add_entry(sub, "m5", "agent-selected", %{"type" => "agent-selected"})
    end

    test "final?/1: an answer ends its turn when it stopped with text and nothing still runs" do
      assert final?(msg(7))
      refute final?(msg(1))
      refute final?(put_in(msg(7)["error"], %{"message" => "boom"}))
      refute final?(put_in(msg(7)["content"], [%{"type" => "text", "text" => " "}]))

      running = shell("t1", "mix test", "", nil) |> put_in(["state", "status"], "running")
      refute final?(%{msg(7) | "content" => msg(7)["content"] ++ [running]})
    end
  end

  describe "transcript tools" do
    test "the status a tool shows follows its state" do
      read = fn state -> %{"type" => "tool", "id" => "t1", "name" => "read", "state" => state} end

      command = fn meta ->
        put_in(shell("t1", "mix test", "", nil), ["state", "metadata"], meta)
      end

      for {part, status} <- [
            {shell("t1", "mix test", "6 tests, 0 failures", 0), {"ok", "exit 0"}},
            {command.(%{"status" => "running", "shellID" => "sh_1"}),
             {"background", "background"}},
            {command.(%{"timeout" => true}), {"error", "failed"}},
            {command.(%{"signal" => "SIGTERM"}), {"error", "failed"}},
            {command.(%{"killed" => true}), {"error", "failed"}},
            {command.(%{}), {"ok", "done"}},
            # Without metadata, the line opencode ends a failed command's result with says it.
            {shell("t1", "mix test", "1 failure\nExit code: 2", nil), {"error", "exit 2"}},
            {%{
               "type" => "tool",
               "id" => "t1",
               "name" => "shell",
               "state" => %{
                 "status" => "error",
                 "input" => %{},
                 "error" => %{"message" => "killed"}
               }
             }, {"error", "failed"}},
            {read.(%{"status" => "completed", "input" => %{"path" => "a.ex"}, "content" => []}),
             {"ok", "done"}},
            {read.(%{"status" => "error", "input" => %{}, "error" => %{"message" => "ENOENT"}}),
             {"error", "failed"}},
            {read.(%{"status" => "running", "input" => %{"path" => "a.ex"}}),
             {"running", "running"}},
            {read.(%{"status" => "streaming", "input" => "{\"pa"}), {"running", "running"}}
          ] do
        {state, label} = status
        assert text(show(answer("msg_a", [part])), "[data-tool-status=#{state}]") == label
      end
    end

    test "long shell output keeps the start and the final diagnostic without splitting characters" do
      output = "Start\n" <> String.duplicate("🟠", 3000) <> "\nLast failure"
      html = show(answer("msg_a", [shell("t1", "mix test", output, 1)]))
      shown = text(html, "#tool-t1-output")
      assert String.starts_with?(shown, "Start")
      assert shown =~ "… (truncated)"
      assert String.ends_with?(shown, "Last failure")
      refute shown =~ "�"
    end

    test "a command shows its call and output; a long call is shown whole under the header" do
      html = show(answer("msg_a", [shell("t1", "mix test", "green", 0)]))
      assert text(html, "[data-tool=shell] [data-tool-name]") == "shell"
      assert text(html, "[data-tool=shell] [data-tool-call]") == "mix test"
      assert text(html, "[data-tool=shell] pre[data-tool-output]") == "green"

      html = show(answer("msg_a", [shell("t1", "cd a\nmix test", "ok", 0)]))
      assert text(html, "[data-tool=shell] [data-tool-call]") == "cd a"
      assert text(html, "[data-tool=shell] > pre:not([data-tool-output])") == "cd a mix test"

      # Output a running command has put out so far shows on its call.
      running = put_in(shell("t1", "mix test", "", nil), ["state", "status"], "running")
      html = render_component(&tool_part/1, part: running, output: "3 tests")
      assert text(html, "#tool-t1-output") == "3 tests"

      read = done("t1", "read", %{"path" => "a.ex", "limit" => 5}, "defmodule A")

      assert text(show(answer("msg_a", [read])), "[data-tool=read] [data-tool-call]") ==
               "a.ex:1-5"

      assert text(show(answer("msg_a", [Enum.at(msg(2)["content"], 0)])), "[data-tool-call]") ==
               "hello"
    end

    test "an edit shows the diff of what it replaced, and a write the file it wrote" do
      html = show(%{msg(4) | "id" => "msg_e"} |> then(&answer(&1["id"], &1["content"])))
      assert text(html, "[data-tool=edit] [data-diff]") =~ "- def hello, do: :world"
      assert text(html, "[data-tool=edit] [data-diff]") =~ "+ def hello, do: :moon"
      refute found?(html, "[data-tool-output]")
      refute text(html, "[data-tool=edit]") =~ "Edited demo.ex"

      write = done("t1", "write", %{"path" => "a.ex", "content" => "defmodule A"}, "Wrote")
      html = show(answer("msg_a", [write]))
      assert text(html, "[data-tool=write] > pre:not([data-tool-output])") == "defmodule A"
    end

    test "a background subagent shows the prompt without the parent's launch instructions" do
      part =
        done(
          "s1",
          "subagent",
          %{"prompt" => "Check the tests"},
          ~s(You will receive a <background-result kind="subagent"> message.)
        )
        |> put_in(["state", "metadata"], %{"status" => "running", "sessionID" => "ses_child"})

      html = show(answer("msg_a", [part]))
      assert found?(html, "#tool-s1 [data-tool-status=background]")
      assert text(html, "#tool-s1 [data-subagent]") == "Check the tests"
    end

    test "subagents, todos, issue statuses and unknown tools" do
      html =
        show(
          answer("msg_a", [
            done(
              "s1",
              "subagent",
              %{"agent" => "general", "description" => "Fix it", "prompt" => "Fix the tests"},
              "Fixed **all**"
            ),
            done(
              "t1",
              "todowrite",
              %{"todos" => [%{"content" => "Write", "status" => "completed"}]},
              "ok"
            ),
            done("i1", "conductor_set_issue_status", %{"number" => 12, "status" => "Done"}, "ok"),
            done("x1", "mystery", %{"depth" => 3}, "Deep")
          ])
        )

      assert text(html, "#tool-s1 [data-tool-call]") == "general: Fix it"
      assert text(html, "#tool-s1 [data-subagent] strong") == "all"
      refute found?(html, "#tool-s1 [data-tool-output]")
      assert found?(html, "#tool-t1 [data-todos] li[data-todo=completed]")
      assert text(html, "#tool-i1 [data-tool-call]") == "#12 → Done"
      assert text(html, "#tool-x1 [data-tool-call]") == ~s({"depth":3})
      assert text(html, "#tool-x1 [data-tool-output]") == "Deep"
      # Only tools with something besides their output get a body for it.
      refute found?(html, "#tool-x1 > div.border-t")
    end

    test "a closed fold summarises what was done and what failed" do
      reasoning = %{"type" => "reasoning", "text" => "Hm."}
      read = &done(&1, "read", %{"path" => &2}, "defmodule")

      messages = [
        user("Go") |> Map.put("id", "m0"),
        assistant("m1", [reasoning, read.("t1", "a.ex")], "tool-calls"),
        assistant("m2", [read.("t2", "a.ex"), read.("t3", "b.ex")], "tool-calls"),
        assistant("m3", [shell("t4", "mix test", "Exit code: 1", 1)], "tool-calls"),
        assistant("m4", [%{"type" => "text", "text" => "Done."}], "stop")
      ]

      {[_user, work, _answer], _} = transcript("ses", "head", events(messages))
      html = show(work)

      assert text(html, "details:not([open]) > summary [data-row-text]") ==
               "Thought, read 2 files, ran 1 command"

      assert text(html, "[data-row-note]") == "· 1 failed"
      assert found?(html, "[data-work] [data-model-response] [data-tool=shell]")
    end
  end

  describe "timings" do
    test "a tool's recorded duration is shown, from zero up" do
      for {ms, expected} <- [{0, "0ms"}, {125, "125ms"}, {1250, "1.3s"}, {61_000, "1m 1s"}] do
        part =
          put_in(shell("t1", "true", "ok", 0)["time"], %{"ran" => 1000, "completed" => 1000 + ms})

        assert text(show(answer("msg_a", [part])), "#tool-t1-duration[data-tool-duration]") ==
                 expected
      end

      assert text(show(answer("msg_a", [Enum.at(msg(6)["content"], 0)])), "[data-tool-duration]") ==
               "32ms"
    end

    test "an answer names its model and variant and how long it took, once" do
      html = show(%{id: "a", kind: "assistant", message: msg(1), output: %{}})

      assert text(html, "#a-timing[data-model-duration]") ==
               "anthropic/claude-haiku-5.5 (low) · 1.4s"

      several = %{
        msg(7)
        | "content" => [
            %{"type" => "text", "text" => "Hello"},
            %{"type" => "text", "text" => "Done"}
          ]
      }

      html = show(%{id: "b", kind: "assistant", message: several, output: %{}})
      assert text(html, "[data-response-content]") =~ ~r/Hello.*Done/
      assert Enum.count(find(html, "[data-model-duration]")) == 1

      # An answer still being written has no timing yet.
      writing = %{msg(7) | "time" => %{"created" => 1}}

      refute found?(
               show(%{id: "c", kind: "assistant", message: writing, output: %{}}),
               "[data-model-duration]"
             )
    end

    test "a fold says how long its turn took" do
      {[_, work | _], _} = transcript("ses", "head", events(@messages))
      assert text(show(work), "summary [data-row-meta]") == "10s"
    end

    test "run_duration/2 is none before the run starts, then counts to now or its end" do
      start = ~U[2026-10-08 12:00:00Z]
      run = &%{status: &1, inserted_at: start, updated_at: &2}
      later = ~U[2026-10-09 12:00:00Z]

      assert run_duration(run.(:picked_up, start), later) == "—"
      assert run_duration(run.(:completed, ~U[2026-10-08 12:26:59Z]), later) == "26m"
      assert run_duration(run.(:failed, ~U[2026-10-08 13:05:00Z]), later) == "1h 5m"

      for status <- ~w(provisioning running waiting_for_input handing_off)a do
        under_way = run.(status, ~U[2026-10-08 12:01:00Z])
        assert run_duration(under_way, ~U[2026-10-08 12:00:59Z]) == "<1m"
        assert run_duration(under_way, ~U[2026-10-08 14:02:00Z]) == "2h 2m"
      end
    end

    test "local_time/1 shows the time for today and the date too for another day" do
      assert local_time(DateTime.utc_now()) =~ ~r/^\d\d:\d\d$/
      assert local_time(~U[2020-03-07 12:00:00Z]) =~ ~r/^\d{1,2} Mar \d\d:\d\d$/
      assert local_time(nil) == ""
    end
  end

  test "cut output keeps whole characters: the start of a result, the end of running output" do
    text = String.duplicate("✓", 5)

    assert truncate(text, 7) == "✓✓\n… (truncated)"
    assert tail_text(text, 7) == "… (truncated)\n✓✓"
    assert String.valid?(truncate(text, 8)) and String.valid?(tail_text(text, 8))
    assert truncate("short", 10) == "short" and tail_text("short", 10) == "short"
    assert tail_text(nil, 10) == ""
  end

  test "notes, compactions, stops, retries, errors and unknown kinds" do
    note = %{
      id: "n",
      kind: "conductor.note",
      message: %{"title" => "Setup", "text" => "mix deps.get"}
    }

    html = show(note)
    assert text(html, "details[data-note]:not([open]) > summary [data-rule]") == "Setup"

    assert text(html, "details[data-note] > pre[tabindex='0'][aria-label='Setup']") ==
             "mix deps.get"

    html = show(put_in(note.message["text"], ""))
    assert text(html, "[data-rule]") == "Setup"
    refute found?(html, "details")

    compaction =
      &show(%{id: "c", kind: "compaction", message: Map.merge(%{"type" => "compaction"}, &1)})

    assert text(compaction.(%{"status" => "running"}), "[data-rule]") == "compacting context…"

    assert text(
             compaction.(%{"status" => "failed", "error" => %{"message" => "No room"}}),
             "[data-rule]"
           ) ==
             "context compaction failed · No room"

    html = compaction.(%{"status" => "completed", "summary" => "We **did** things"})
    assert text(html, "details > summary [data-rule]") == "context compacted"
    assert text(html, "details strong") == "did"

    idle = &show(%{id: "i", kind: "idle", message: Map.merge(%{"type" => "idle"}, &1)})

    assert text(
             idle.(%{"outcome" => "failed", "error" => %{"message" => "Bad key"}}),
             "[data-idle=failed]"
           ) ==
             "failed · Bad key"

    assert text(idle.(%{"outcome" => "interrupted"}), "[data-idle=interrupted]") == "stopped"

    retrying =
      %{msg(7) | "time" => %{"created" => 1}}
      |> Map.put("retry", %{"attempt" => 2, "error" => %{"message" => "Overloaded"}})

    html = show(%{id: "r", kind: "assistant", message: retrying, output: %{}})
    assert text(html, "#r-retry[data-retry]") == "Retrying (attempt 2) after: Overloaded"

    failed = Map.merge(msg(7), %{"finish" => "error", "error" => %{"message" => "Bad key"}})

    assert text(show(%{id: "e", kind: "assistant", message: failed, output: %{}}), "[data-error]") ==
             "Error: Bad key"

    truncated = %{msg(7) | "finish" => "length"}

    assert text(
             show(%{id: "l", kind: "assistant", message: truncated, output: %{}}),
             "[data-error]"
           ) ==
             "Response was truncated before completion."

    assert text(show(%{id: "s", kind: "synthetic", text: "Subagent done"}), "[data-synthetic]") ==
             "Subagent done"

    assert text(show(%{id: "x", kind: "other"}), "div") == "other"
  end

  # What `selector` matches in a rendered component, and the text of the first match with its white space put right.
  defp find(html, selector), do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector)
  defp found?(html, selector), do: Enum.count(find(html, selector)) > 0

  defp text(html, selector) do
    case Enum.at(find(html, selector), 0) do
      nil -> nil
      node -> node |> LazyHTML.text() |> String.split() |> Enum.join(" ")
    end
  end

  defp show(item), do: render_component(&transcript_item/1, item: item)

  defp msg(index), do: Enum.at(@messages, index)
  defp mid(index), do: msg(index)["id"]

  # Messages as the stored events `transcript/3` reads.
  defp events(messages),
    do: Enum.map(messages, &%{entry: &1["id"], kind: &1["type"], payload: &1})

  # The stream operations as LiveView applies them.
  defp apply_ops(items, ops) do
    Enum.reduce(ops, items, fn
      {:insert, item}, items ->
        case Enum.find_index(items, &(&1.id == item.id)) do
          nil -> items ++ [item]
          index -> List.replace_at(items, index, item)
        end

      {:delete, id}, items ->
        Enum.reject(items, &(&1.id == id))
    end)
  end

  defp user(text), do: %{"type" => "user", "text" => text, "time" => %{"created" => 1}}

  defp assistant(id, content, finish) do
    %{
      "id" => id,
      "type" => "assistant",
      "model" => %{"providerID" => "faux", "id" => "faux-1"},
      "finish" => finish,
      "content" => content,
      "time" => %{"created" => 2, "completed" => 3}
    }
  end

  # An answer item with these parts.
  defp answer(id, content),
    do: %{id: id, kind: "assistant", message: assistant(id, content, "tool-calls"), output: %{}}

  defp done(id, name, input, result) do
    %{
      "type" => "tool",
      "id" => id,
      "name" => name,
      "state" => %{
        "status" => "completed",
        "input" => input,
        "content" => [%{"type" => "text", "text" => result}],
        "metadata" => %{}
      },
      "time" => %{}
    }
  end

  # A shell call that completed; `exit` goes in its metadata unless it is nil.
  defp shell(id, command, output, exit) do
    part = done(id, "shell", %{"command" => command}, output)
    if exit, do: put_in(part, ["state", "metadata"], %{"exit" => exit}), else: part
  end
end
