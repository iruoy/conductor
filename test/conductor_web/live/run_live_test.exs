defmodule ConductorWeb.RunLiveTest do
  use ConductorWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import Conductor.Fixtures
  alias Conductor.{Coordinator, FakeOpenCode, Runs}

  @moduletag :tmp_dir

  # Real opencode messages: two turns, the first with glob, grep, read, edit and two shell calls (one fails).
  @messages "test/support/opencode_messages.json" |> File.read!() |> JSON.decode!()

  setup %{tmp_dir: dir} do
    project = project_fixture(%{repo: repo_fixture(%{clone_url: git_remote(dir)})})
    settings_fixture()
    stub_github()
    start_workers(dir)

    Runs.subscribe()
    %{project: project}
  end

  # A conversation's live state as the runner sends it; idle unless told otherwise.
  defp live_state(fields \\ %{}) do
    Map.merge(%{"busy" => false, "streaming" => nil, "output" => %{}, "inbox" => []}, fields)
  end

  defp feed(run_id, sid, role, type, messages, live \\ live_state()) do
    Runs.record_feed(run_id, sid, role, %{"type" => type, "messages" => messages, "live" => live})
  end

  defp update(run_id, sid, role, messages, live \\ live_state()),
    do: feed(run_id, sid, role, "update", messages, live)

  defp msg(index), do: Enum.at(@messages, index)
  defp mid(index), do: msg(index)["id"]

  # The id of the (first) tool call of a sample message.
  defp call_id(index), do: Enum.find(msg(index)["content"], &(&1["type"] == "tool"))["id"]

  defp item(sid, id), do: "#items-ev-#{sid}-#{id}"

  defp user(id, text, at),
    do: %{"id" => id, "type" => "user", "text" => text, "time" => %{"created" => at}}

  defp reply(id, content, at, extra \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "type" => "assistant",
        "agent" => "conductor",
        "model" => %{"providerID" => "faux", "id" => "faux-1"},
        "finish" => "stop",
        "content" => content,
        "time" => %{"created" => at, "completed" => at + 1500}
      },
      extra
    )
  end

  defp text(text), do: %{"type" => "text", "text" => text}

  defp call(id, name, state),
    do: %{"type" => "tool", "id" => id, "name" => name, "state" => state, "time" => %{}}

  defp idle(id, outcome, at, extra \\ %{}),
    do:
      Map.merge(
        %{"id" => id, "type" => "idle", "outcome" => outcome, "time" => %{"created" => at}},
        extra
      )

  defp ids(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("id")
  end

  defp assert_unique_ids(view) do
    ids = ids(view, "[id]")
    assert ids |> Enum.frequencies() |> Enum.filter(fn {_id, count} -> count > 1 end) == []
  end

  describe "transcript" do
    test "confirming a repair rechecks the board and respects a new hold", %{
      conn: conn,
      project: project
    } do
      run =
        run_fixture(project, "shop-50", %{
          status: :completed,
          branch: "feature/50",
          pr_url: "https://github.com/acme/shop/pull/84"
        })

      head = String.duplicate("b", 40)

      assert :ok =
               Runs.record_conflict(run.id, %{
                 "status" => "manual",
                 "base" => "main",
                 "pr" => 84,
                 "head" => head
               })

      {:ok, view, _} = live(conn, ~p"/runs/#{run.id}")
      stub_github(status: "Backlog")
      view |> element("#confirm-repair-#{head}-confirm") |> render_click()
      assert has_element?(view, "#flash-error", "changed")
      refute Runs.conflict(run.id)["approval"]
      assert Runs.get_run!(run.id).status == :completed
      refute_received {:github_status, _, _}
      refute_received {:github_comment, _, _}
    end

    test "conflict status follows the poller and the repair is attributed to Conductor", %{
      conn: conn,
      project: project
    } do
      run = run_fixture(project, "shop-50", %{status: :completed, branch: "feature/50"})
      update(run.id, "ses_head", "head", [user("u1", "Recovery", 1)])
      {:ok, view, _} = live(conn, ~p"/runs/#{run.id}")
      refute has_element?(view, "#run-conflict")
      head = String.duplicate("a", 40)

      assert :ok =
               Runs.record_conflict(run.id, %{
                 "status" => "manual",
                 "base" => "main",
                 "pr" => 84,
                 "head" => head
               })

      assert has_element?(view, "#run-conflict", "automatic repair off")
      assert has_element?(view, "#resolve-conflict[aria-controls=confirm-repair-#{head}]")
      assert has_element?(view, "#confirm-repair-#{head}-confirm")
      assert :ok = Runs.record_conflict(run.id, %{"status" => "queued", "base" => "main"})
      assert has_element?(view, "#run-conflict", "waiting for a free slot")
      refute has_element?(view, "#resolve-conflict")

      {:ok, _} = Runs.resume_review(run)
      assert :ok = Runs.record_conflict(run.id, %{"status" => "resolving", "base" => "main"})
      update(run.id, "ses_head", "head", [user("msg_conflict123", "Resolve conflicts", 2)])
      assert has_element?(view, "#run-conflict", "Resolving conflicts with main")
      assert has_element?(view, "#transcript [data-from=conductor]", "Resolve conflicts")
      {:ok, reloaded, _} = live(conn, ~p"/runs/#{run.id}")
      assert has_element?(reloaded, "#run-conflict", "Resolving conflicts with main")
      refute has_element?(reloaded, "#tab-conductor")
      assert :ok = Runs.record_conflict(run.id, %{})
      refute has_element?(reloaded, "#run-conflict")
    end

    test "a Codex follow-up shows its progress and is attributed to Conductor", %{
      conn: conn,
      project: project
    } do
      run = run_fixture(project, "shop-64", %{status: :completed, branch: "feature/64"})
      update(run.id, "ses_head", "head", [user("u1", "Admin portal", 1)])
      {:ok, view, _} = live(conn, ~p"/runs/#{run.id}")
      refute has_element?(view, "#run-review-fix")
      assert :ok = Runs.record_review_fix(run.id, %{"status" => "queued"})
      assert has_element?(view, "#run-review-fix", "waiting for a free slot")
      {:ok, _} = Runs.resume_review(run)
      assert :ok = Runs.record_review_fix(run.id, %{"status" => "fixing"})
      update(run.id, "ses_head", "head", [user("msg_review123", "Address findings", 2)])
      assert has_element?(view, "#run-review-fix", "Addressing Codex findings")
      assert has_element?(view, "#transcript [data-from=conductor]", "Address findings")
      {:ok, reloaded, _} = live(conn, ~p"/runs/#{run.id}")
      assert has_element?(reloaded, "#run-review-fix", "Addressing Codex findings")
      refute has_element?(reloaded, "#tab-conductor")
      assert :ok = Runs.record_review_fix(run.id, %{})
      refute has_element?(reloaded, "#run-review-fix")
    end

    test "only the instructions generated for the initial issue start folded", %{
      conn: conn,
      project: project
    } do
      issue =
        snapshot("shop-12", "Checkout", %{
          "description" => "## How to work\n\nUse the existing API.",
          "subtasks" => [snapshot("shop-13", "Build checkout", %{"blocked_by" => []})]
        })

      run = run_fixture(project, "shop-12", %{status: :running, issue_snapshot: issue})
      prompt = Conductor.Prompt.render(issue, project, "feature/12", "main", run.id)
      update(run.id, "ses_head", "head", [user("initial", prompt, 1), user("reply", prompt, 2)])
      {:ok, view, _} = live(conn, ~p"/runs/#{run.id}")

      assert has_element?(view, "#transcript [data-from=issue]", "Use the existing API.")
      assert has_element?(view, "#transcript [data-from=issue] h3", "Build checkout")
      refute has_element?(view, "#transcript [data-from=issue]", "git working tree")
      assert has_element?(view, "details#ev-ses_head-initial-instructions:not([open]) > summary")
      assert has_element?(view, "#ev-ses_head-initial-instructions li", "git working tree")
      assert has_element?(view, "#transcript [data-from=you]", "git working tree")
    end

    test "a subagent result folds into a named row on arrival and after reload", %{
      conn: conn,
      project: project
    } do
      run = run_fixture(project, "shop-50", %{status: :running})
      sid = "ses_head50"
      update(run.id, sid, "head", [user("u1", "Implement recovery", 1)])
      {:ok, view, _} = live(conn, ~p"/runs/#{run.id}")

      result = %{
        "id" => "result1",
        "time" => %{"created" => 2},
        "type" => "synthetic",
        "description" => "Generate secure recovery flow",
        "metadata" => %{"source" => "subagent", "childID" => "ses_child", "state" => "completed"},
        "text" => """
        <background-result kind="subagent" sessionID="ses_child" state="completed" description="Generate secure recovery flow">
        #53 committed as `d85f517`.

        - **19 assertions** passed.
        </background-result>
        """
      }

      update(run.id, sid, "head", [result])
      {:ok, reloaded, _} = live(conn, ~p"/runs/#{run.id}")

      for page <- [view, reloaded] do
        row = "#ev-#{sid}-result1-result"

        assert has_element?(
                 page,
                 row <> ":not([open]) > summary",
                 "Generate secure recovery flow"
               )

        assert has_element?(page, row <> " [data-row-meta]", "Completed")
        assert has_element?(page, row <> " code", "d85f517")
        assert has_element?(page, row <> " li strong", "19 assertions")
        refute has_element?(page, "#transcript", ~r/background-result|ses_child/)
      end
    end

    test "a finished turn folds into one closed row before its answer", %{
      conn: conn,
      project: project
    } do
      run = run_fixture(project, "shop-3", %{status: :running})
      sid = "ses_head3"
      feed(run.id, sid, "head", "snapshot", @messages)

      {:ok, view, _html} = live(conn, ~p"/runs/#{run.id}")
      assert has_element?(view, "#tab-#{sid}[aria-selected=true]")

      # The first prompt is the issue, the next one you.
      assert has_element?(view, item(sid, mid(0)) <> " [data-from=issue]")
      assert has_element?(view, item(sid, mid(9)) <> " [data-from=you]")

      # The answers before the final one are one closed row, where the first of them was.
      work = item(sid, mid(1)) <> " > details:not([open])"
      assert has_element?(view, work <> " > summary [data-row-text]")
      assert has_element?(view, work <> " > summary [data-row-meta]")
      assert has_element?(view, work <> " > summary [data-row-note]", "1 failed")
      for i <- 2..6, do: refute(has_element?(view, item(sid, mid(i))))

      # Inside, each tool shows as it is best read.
      assert has_element?(view, work <> " [data-work] #tool-#{call_id(1)}[data-tool=glob]")
      assert has_element?(view, work <> " #tool-#{call_id(2)} [data-tool-output]")
      assert has_element?(view, work <> " #tool-#{call_id(3)}[data-tool=read] [data-tool-call]")
      assert has_element?(view, work <> " #tool-#{call_id(4)} [data-diff] .gd")
      assert has_element?(view, work <> " #tool-#{call_id(4)} [data-diff] .gi")
      refute has_element?(view, work <> " #tool-#{call_id(4)} [data-tool-output]")
      assert has_element?(view, "#tool-#{call_id(5)} [data-tool-status=ok]", "exit 0")
      assert has_element?(view, "#tool-#{call_id(6)} [data-tool-status=error]", "exit 1")
      assert has_element?(view, "#tool-#{call_id(6)} [data-tool-duration]")

      # The answer stays, with the model that gave it and how long it took.
      assert has_element?(view, item(sid, mid(7)) <> " [data-from=agent]")
      assert has_element?(view, item(sid, mid(7)) <> " [data-model-duration]")

      # An execution that went well is no row of its own.
      refute has_element?(view, item(sid, mid(8)))
      assert has_element?(view, item(sid, mid(10)) <> " [data-work] #tool-#{call_id(10)}")
      assert has_element?(view, item(sid, mid(11)) <> " [data-from=agent]")
      refute has_element?(view, "#indicator")
      assert_unique_ids(view)
    end

    test "messages that come one by one show as a reload shows them", %{
      conn: conn,
      project: project
    } do
      run = run_fixture(project, "shop-5", %{status: :running})
      sid = "ses_head5"
      {:ok, view, _html} = live(conn, ~p"/runs/#{run.id}")
      busy = live_state(%{"busy" => true})

      update(run.id, sid, "head", [msg(0)], busy)
      assert has_element?(view, item(sid, mid(0)) <> " [data-from=issue]")
      assert has_element?(view, "#indicator .loading")

      # A call comes first as running, and again once it is done.
      running =
        put_in(msg(1), ["content", Access.at(1), "state"], %{
          "status" => "running",
          "input" => %{"pattern" => "*.ex"}
        })

      running = put_in(running, ["time"], Map.delete(running["time"], "completed"))
      update(run.id, sid, "head", [running], busy)
      assert has_element?(view, "#tool-#{call_id(1)} [data-tool-status=running]")
      refute has_element?(view, "#indicator")

      update(run.id, sid, "head", [msg(1)], busy)
      assert has_element?(view, "#tool-#{call_id(1)} [data-tool-status=ok]")
      assert has_element?(view, "#indicator")

      # While the turn goes on, every answer shows.
      for i <- 2..6, do: update(run.id, sid, "head", [msg(i)], busy)
      for i <- 1..6, do: assert(has_element?(view, item(sid, mid(i)) <> " [data-model-response]"))
      refute has_element?(view, "[data-work]")
      assert_unique_ids(view)

      # The answer folds the turn; several messages may come in one update.
      update(run.id, sid, "head", [msg(7), msg(8)])
      update(run.id, sid, "head", Enum.slice(@messages, 9..12))

      {:ok, reloaded, _html} = live(conn, ~p"/runs/#{run.id}")
      assert ids(view, "#transcript > [id]") == ids(reloaded, "#transcript > [id]")
      assert has_element?(view, item(sid, mid(1)) <> " [data-work]")
      assert has_element?(view, item(sid, mid(10)) <> " [data-work]")
      refute has_element?(view, item(sid, mid(2)))
      assert_unique_ids(view)

      # An answer that went into a fold and changes reads the transcript again.
      update(run.id, sid, "head", [put_in(msg(2), ["agent"], "build")])
      assert ids(view, "#transcript > [id]") == ids(reloaded, "#transcript > [id]")
    end

    test "a conversation's first prompt from the head agent, and an empty resume prompt", %{
      conn: conn,
      project: project
    } do
      run = run_fixture(project, "shop-15", %{status: :running})
      update(run.id, "ses_h", "head", [user("msg_1", "The issue", 1), user("msg_2", "", 2)])
      update(run.id, "ses_s", "sub:Write the tests", [user("msg_1", "Write tests", 3)])

      {:ok, view, _html} = live(conn, ~p"/runs/#{run.id}")
      assert has_element?(view, item("ses_h", "msg_1") <> " [data-from=issue]")
      refute has_element?(view, item("ses_h", "msg_2"))

      assert has_element?(view, "#tab-ses_s", "Write the tests")
      view |> element("#tab-ses_s") |> render_click()
      assert has_element?(view, item("ses_s", "msg_1") <> " [data-from=head]")
    end

    test "tools are shown by name, and others with their input and result", %{
      conn: conn,
      project: project
    } do
      run = run_fixture(project, "shop-16", %{status: :running})

      done = fn input, content ->
        %{"status" => "completed", "input" => input, "content" => [text(content)]}
      end

      calls = [
        call(
          "w1",
          "write",
          done.(%{"path" => "a.ex", "content" => "defmodule A do\nend"}, "Wrote")
        ),
        call(
          "s1",
          "subagent",
          done.(
            %{"agent" => "general", "description" => "Fix tests", "prompt" => "Make them pass"},
            "They **pass**"
          )
        ),
        call(
          "t1",
          "todowrite",
          done.(
            %{
              "todos" => [
                %{"content" => "Write", "status" => "completed"},
                %{"content" => "Test", "status" => "in_progress"}
              ]
            },
            "ok"
          )
        ),
        call(
          "i1",
          "conductor_set_issue_status",
          done.(%{"number" => 12, "status" => "Done"}, "Moved")
        ),
        call("x1", "mystery", done.(%{"depth" => 3}, "Deep result")),
        call("e1", "read", %{
          "status" => "error",
          "input" => %{"path" => "gone.ex"},
          "error" => %{"message" => "ENOENT"}
        })
      ]

      update(run.id, "ses_h", "head", [
        user("msg_0", "Go", 1),
        reply("msg_1", calls, 2, %{"finish" => "tool-calls"})
      ])

      {:ok, view, _html} = live(conn, ~p"/runs/#{run.id}")

      assert has_element?(
               view,
               "#tool-w1[data-tool=write] pre[aria-label='Written file content']"
             )

      assert has_element?(view, "#tool-s1 [data-subagent] strong", "pass")
      assert has_element?(view, "#tool-t1 [data-todos] li[data-todo=completed]")
      assert has_element?(view, "#tool-t1 [data-todos] li[data-todo=in_progress]")
      assert has_element?(view, "#tool-i1 [data-tool-call]", "#12 → Done")
      assert has_element?(view, "#tool-x1[data-tool=mystery] [data-tool-call]", "depth")
      assert has_element?(view, "#tool-x1 [data-tool-output]", "Deep result")
      assert has_element?(view, "#tool-e1 [data-tool-status=error]")
      assert has_element?(view, "#tool-e1 [data-tool-output]", "ENOENT")
      assert_unique_ids(view)
    end

    test "setup output opens in run details without taking a conversation tab", %{
      conn: conn,
      project: project
    } do
      run = run_fixture(project, "setup-38", %{status: :running})
      Runs.record_note(run.id, "setup", %{"title" => "Setup script", "text" => " \n\t"})
      {:ok, view, _} = live(conn, ~p"/runs/#{run.id}")
      refute has_element?(view, "#conversations")
      view |> element("#show-run-details") |> render_click()
      refute has_element?(view, "[data-note]")

      Runs.record_note(run.id, "setup", %{"title" => "Setup script", "text" => "Installed <test>"})

      update(run.id, "ses_head", "head", [user("u1", "Ready", 1)])
      {:ok, reloaded, _} = live(conn, ~p"/runs/#{run.id}")

      for page <- [view, reloaded] do
        refute has_element?(page, "#tab-conductor")
        assert has_element?(page, "#tab-ses_head[aria-selected=true]")
        refute has_element?(page, "#run-notes [data-note]")
        page |> element("#show-run-details") |> render_click()

        assert has_element?(
                 page,
                 "#run-details-dialog #run-notes details[data-note] pre",
                 "Installed <test>"
               )

        refute has_element?(page, "#transcript [data-note]")
        assert has_element?(page, "#transcript [data-from=issue]", "Ready")
      end
    end
  end

  describe "live state" do
    test "streams reasoning and text until the answer comes with them", %{
      conn: conn,
      project: project
    } do
      run = run_fixture(project, "shop-30", %{status: :running})
      {:ok, view, _html} = live(conn, ~p"/runs/#{run.id}")

      streaming = fn text, reasoning ->
        streaming = %{"message" => "msg_a", "text" => text, "reasoning" => reasoning}

        update(
          run.id,
          "ses_h",
          "head",
          [],
          live_state(%{"busy" => true, "streaming" => streaming})
        )
      end

      update(run.id, "ses_h", "head", [user("msg_0", "Go", 1)], live_state(%{"busy" => true}))
      assert has_element?(view, "#indicator .loading")

      # Reasoning shows as it streams in, and becomes a closed line when the text starts.
      streaming.("", "Let me see")
      assert has_element?(view, "#live-thinking[data-thinking]")
      refute has_element?(view, "#indicator")

      # Markdown is rendered, and HTML in it is shown as text.
      streaming.("Thinking out loud in **bold** <script>x</script>", "Let me see")
      assert has_element?(view, "#live [data-from=agent] .prose strong")
      assert has_element?(view, "details#live-thinking:not([open])")
      refute has_element?(view, "#live script")

      # A task list keeps its checkboxes, which cannot be toggled.
      streaming.("- [x] done\n- [ ] todo", "Let me see")
      assert has_element?(view, "#live .prose li input[type=checkbox][checked][disabled]")
      assert has_element?(view, "#live .prose li input[type=checkbox][disabled]:not([checked])")

      # The transcript and what streams in share one scroller.
      assert has_element?(view, "#transcript-scroller[phx-hook] [role=log] #transcript")
      assert has_element?(view, "#transcript-scroller [role=log] #live")

      # The answer comes with its text: it is no longer streamed.
      answer =
        reply("msg_a", [%{"type" => "reasoning", "text" => "Let me see"}, text("Done.")], 5)

      streaming_state = %{"message" => "msg_a", "text" => "Done.", "reasoning" => "Let me see"}

      update(
        run.id,
        "ses_h",
        "head",
        [answer],
        live_state(%{"busy" => true, "streaming" => streaming_state})
      )

      refute has_element?(view, "#live")
      assert has_element?(view, item("ses_h", "msg_a") <> " [data-from=agent]")
      assert has_element?(view, "#ev-ses_h-msg_a-reasoning-0")
    end

    test "a running shell command shows its output on its call", %{conn: conn, project: project} do
      run = run_fixture(project, "shop-31", %{status: :running})
      {:ok, view, _html} = live(conn, ~p"/runs/#{run.id}")

      running = %{"status" => "running", "input" => %{"command" => "mix test"}, "metadata" => %{}}
      answer = reply("msg_a", [call("c1", "shell", running)], 2, %{"finish" => "tool-calls"})
      output = &live_state(%{"busy" => true, "output" => &1})

      update(run.id, "ses_h", "head", [user("msg_0", "Go", 1), answer], output.(%{}))
      assert has_element?(view, "#tool-c1 [data-tool-status=running]")
      refute has_element?(view, "#tool-c1-output")

      update(run.id, "ses_h", "head", [], output.(%{"c1" => "3 tests"}))
      assert has_element?(view, "#tool-c1-output[phx-hook=ToolOutputScroller]", "3 tests")
      update(run.id, "ses_h", "head", [], output.(%{"c1" => "3 tests, 0 failures"}))
      assert has_element?(view, "#tool-c1-output", "3 tests, 0 failures")

      # Output of a call whose answer has not come yet shows on its own.
      update(run.id, "ses_h", "head", [], output.(%{"c1" => "3 tests", "c2" => "compiling"}))
      assert has_element?(view, "#live-tool-c2", "compiling")

      completed = %{
        "status" => "completed",
        "input" => %{"command" => "mix test"},
        "content" => [text("all green")],
        "metadata" => %{"exit" => 0}
      }

      done = reply("msg_a", [call("c1", "shell", completed)], 2, %{"finish" => "tool-calls"})
      update(run.id, "ses_h", "head", [done], output.(%{}))
      assert has_element?(view, "#tool-c1-output", "all green")
      assert has_element?(view, "#tool-c1 [data-tool-status=ok]")
      refute has_element?(view, "#live")
    end

    test "retries, errors, failed executions and compactions", %{conn: conn, project: project} do
      run = run_fixture(project, "compact-1", %{status: :running})

      # An answer shows that it is retried until it completes.
      retrying =
        reply("msg_a", [], 2, %{
          "finish" => nil,
          "retry" => %{"attempt" => 2, "error" => %{"message" => "Overloaded"}},
          "time" => %{"created" => 2}
        })

      failed = reply("msg_b", [], 3, %{"finish" => "error", "error" => %{"message" => "Bad key"}})
      idle = idle("msg_c", "failed", 4, %{"error" => %{"message" => "Bad key"}})

      compaction = %{
        "id" => "msg_d",
        "type" => "compaction",
        "status" => "failed",
        "reason" => "auto",
        "error" => %{"message" => "Provider unavailable"},
        "time" => %{"created" => 5}
      }

      update(run.id, "ses_h", "head", [user("msg_0", "Go", 1), retrying, failed, idle, compaction])

      {:ok, view, _} = live(conn, ~p"/runs/#{run.id}")
      assert has_element?(view, "#ev-ses_h-msg_a-retry[data-retry]")
      assert has_element?(view, item("ses_h", "msg_b") <> " [data-error]")
      assert has_element?(view, item("ses_h", "msg_c") <> " [data-idle=failed]")
      assert has_element?(view, item("ses_h", "msg_d") <> " [data-compaction=failed]")
      assert has_element?(view, "#compaction-failure[role=alert]", "Provider unavailable")
      assert has_element?(view, "#tab-ses_h")

      # An update without a compaction keeps the warning; a compaction that completes clears it.
      update(run.id, "ses_h", "head", [], live_state())
      assert has_element?(view, "#compaction-failure")

      update(run.id, "ses_h", "head", [
        %{compaction | "id" => "msg_e", "status" => "completed", "time" => %{"created" => 6}}
      ])

      refute has_element?(view, "#compaction-failure")
      assert has_element?(view, item("ses_h", "msg_e") <> " [data-compaction=completed]")
      {:ok, reloaded, _} = live(conn, ~p"/runs/#{run.id}")
      refute has_element?(reloaded, "#compaction-failure")
    end
  end

  describe "talking to the agent" do
    test "answers the open question and the run goes on", %{conn: conn, project: project} do
      {:ok, _} = Coordinator.enqueue(project, "shop-2", snapshot("shop-2", "Ask [fake:ask]"))
      assert_receive {:run_updated, %{id: "shop-2-1", status: :waiting_for_input}}, 10_000
      [question] = Runs.list_questions("shop-2-1")
      key = String.replace(question.qid, ~r/[^A-Za-z0-9_-]/, "-")

      {:ok, view, _html} = live(conn, ~p"/runs/shop-2-1")
      assert has_element?(view, "form#answer-#{key} #question-#{key}")
      assert has_element?(view, "#answer-#{key} label[for=answer-#{key}-text]")

      view |> form("#answer-#{key}", %{"text" => "Postgres"}) |> render_submit()
      assert_receive {:run_updated, %{id: "shop-2-1", status: :completed}}, 5_000
      eventually(fn -> refute has_element?(view, "#question-#{key}") end)
      assert [%{answer: answer}] = Runs.list_questions("shop-2-1")
      assert answer =~ "Postgres"
    end

    test "a form question shows its fields and is answered field by field", %{
      conn: conn,
      project: project
    } do
      {:ok, _} = Coordinator.enqueue(project, "shop-40", snapshot("shop-40", "Work [fake:hang]"))
      assert_receive {:run_updated, %{id: "shop-40-1", status: :running}}, 10_000
      await_runner_run("shop-40-1")
      sid = FakeOpenCode.head("shop-40-1")

      form = %{
        "id" => "frm_choice",
        "sessionID" => sid,
        "fields" => [
          %{
            "key" => "db",
            "type" => "single",
            "title" => "Which database?",
            "custom" => true,
            "options" => [
              %{"label" => "Postgres", "description" => "The usual"},
              %{"label" => "SQLite"}
            ]
          },
          %{
            "key" => "envs",
            "type" => "multi",
            "title" => "Where?",
            "options" => [%{"label" => "dev"}, %{"label" => "prod"}]
          },
          %{"key" => "migrate", "type" => "confirm", "title" => "Migrate now?"},
          %{"key" => "note", "type" => "text", "title" => "Anything else?"}
        ]
      }

      FakeOpenCode.put_forms(sid, [form])
      FakeOpenCode.emit(sid, "form.created", %{"sessionID" => sid, "form" => form})
      assert_receive {:run_updated, %{id: "shop-40-1", status: :waiting_for_input}}, 5_000

      {:ok, view, _html} = live(conn, ~p"/runs/shop-40-1")
      assert has_element?(view, "form#answer-frm_choice #question-frm_choice")
      assert has_element?(view, "#answer-frm_choice-db[data-field-type=single] input[type=radio]")
      assert has_element?(view, "#answer-frm_choice-db input#answer-frm_choice-db-custom")
      assert has_element?(view, "#answer-frm_choice-envs input[type=checkbox]")
      assert has_element?(view, "#answer-frm_choice-migrate input.toggle")
      assert has_element?(view, "#answer-frm_choice-note textarea")
      refute has_element?(view, "#prompt")

      view
      |> form("#answer-frm_choice", %{
        "answer" => %{
          "db" => "SQLite",
          "envs" => ["dev", "prod"],
          "migrate" => "true",
          "note" => "  thanks "
        },
        "custom" => %{"db" => ""}
      })
      |> render_submit()

      assert [%{"answer" => reply}] =
               FakeOpenCode.requests("POST", "/api/session/#{sid}/form/frm_choice/reply")

      assert reply == %{
               "db" => "SQLite",
               "envs" => ["dev", "prod"],
               "migrate" => true,
               "note" => "thanks"
             }

      assert_receive {:run_updated, %{id: "shop-40-1", status: :completed}}, 5_000
    end

    test "a waiting run asks its question in the bar, labelled, with how many follow", %{
      conn: conn,
      project: project
    } do
      run = run_fixture(project, "shop-61", %{status: :waiting_for_input})
      {:ok, _} = Runs.upsert_question(run.id, "q1", "Which way?")
      {:ok, q2} = Runs.upsert_question(run.id, "q2", "And then?")

      {:ok, view, _html} = live(conn, ~p"/runs/#{run.id}")
      assert has_element?(view, "#run-status[data-status=waiting_for_input]")
      assert has_element?(view, "#abort")
      refute has_element?(view, "#retry")
      assert has_element?(view, "#prompt-bar #question-q1")
      assert has_element?(view, "#answer-q1 label[for=answer-q1-text]", "Which way?")
      assert has_element?(view, "#questions-more")
      refute has_element?(view, "#prompt")

      # A question opencode dropped goes away.
      Runs.withdraw_question(q2)
      refute has_element?(view, "#questions-more")
      assert has_element?(view, "#question-q1")
    end

    test "sends a message to the agent while it works", %{conn: conn, project: project} do
      {:ok, _} = Coordinator.enqueue(project, "shop-4", snapshot("shop-4", "Work [fake:hang]"))
      assert_receive {:run_updated, %{id: "shop-4-1", status: :running}}, 10_000
      await_runner_run("shop-4-1")
      sid = FakeOpenCode.head("shop-4-1")
      {:ok, view, _html} = live(conn, ~p"/runs/shop-4-1")

      view |> form("#prompt", %{"text" => "Use tabs"}) |> render_submit()
      assert_push_event(view, "prompt:sent", %{id: "prompt"})

      # It waits in the agent's inbox until the agent reads it; then it is part of the transcript.
      eventually(fn -> assert has_element?(view, "#inbox li", "Use tabs") end)
      [%{"id" => id, "payload" => %{"text" => text}}] = FakeOpenCode.get(& &1.inbox[sid])
      FakeOpenCode.update(&put_in(&1.inbox[sid], []))
      FakeOpenCode.emit(sid, "session.inbox.delivered", %{"sessionID" => sid})
      FakeOpenCode.append(sid, [FakeOpenCode.user(id, text)])

      eventually(fn -> refute has_element?(view, "#inbox") end)
      eventually(fn -> assert has_element?(view, item(sid, id) <> " [data-from=you]") end)

      Coordinator.abort("shop-4-1")
      assert_receive {:run_updated, %{id: "shop-4-1", status: :failed}}, 5_000
    end

    test "the message field is disabled until the run is running", %{conn: conn, project: project} do
      run = run_fixture(project, "shop-63", %{status: :picked_up})
      {:ok, view, _html} = live(conn, ~p"/runs/#{run.id}")
      assert has_element?(view, "#prompt textarea[disabled]")
      assert has_element?(view, "#prompt-stop")
      refute has_element?(view, "#prompt-submit")
    end

    test "review feedback resumes the same run and merging removes its prompt", %{
      conn: conn,
      project: project
    } do
      {:ok, run} = Coordinator.enqueue(project, "shop-81", snapshot("shop-81"))
      assert_receive {:run_updated, %{id: "shop-81-1", status: :completed}}, 10_000
      {:ok, view, _} = live(conn, ~p"/runs/#{run.id}")
      assert has_element?(view, "#run-status[data-status=completed]")
      assert has_element?(view, "#prompt textarea:not([disabled])")
      refute has_element?(view, "#abort")

      view
      |> form("#prompt", %{"text" => "Please address the review [fake:hang]"})
      |> render_submit()

      assert_push_event(view, "prompt:sent", %{id: "prompt"})
      eventually(fn -> assert has_element?(view, "#run-status[data-status=running]") end)
      assert has_element?(view, "#abort")
      assert Runs.get_run!(run.id).attempt == 1

      FakeOpenCode.settle(run.id, "completed")
      assert_receive {:run_updated, %{id: "shop-81-1", status: :completed}}, 5_000
      stub_github(pr_state: "closed", pr_merged: true)
      assert :ok = Conductor.Poller.poll()
      assert has_element?(view, "#run-status[data-status=merged]")
      assert has_element?(view, "#tab-#{FakeOpenCode.head(run.id)}[data-state=done]")
      refute has_element?(view, "#prompt-bar")
      refute has_element?(view, "#abort")

      {:ok, view, _} = live(conn, ~p"/runs/#{run.id}")
      refute has_element?(view, "#prompt-bar")
    end
  end

  describe "page frame" do
    test "a running run: breadcrumb, status line, actions, details and the message field", %{
      conn: conn,
      project: project
    } do
      run =
        run_fixture(project, "shop-5", %{
          status: :running,
          branch: "conductor/shop-5",
          workspace_path: "/tmp/ws/shop-5",
          issue_snapshot:
            snapshot("shop-5", "Add a limit", %{"url" => "https://github.com/acme/shop/issues/5"})
        })

      {:ok, view, _html} = live(conn, ~p"/runs/#{run.id}")

      assert has_element?(view, "a#run-back[href='/']")
      assert has_element?(view, "#run-id", "shop-5-1")
      assert has_element?(view, "#run-summary", "Add a limit")
      assert has_element?(view, "#run-status[data-status=running]")
      assert has_element?(view, "#run-branch", "conductor/shop-5")
      assert has_element?(view, "#run-started")
      assert has_element?(view, "a#open-issue[href='https://github.com/acme/shop/issues/5']")

      # Aborting a run that is still going asks first, in a dialog.
      assert has_element?(view, "#abort")
      assert has_element?(view, "dialog#confirm-abort #confirm-abort-confirm")
      refute has_element?(view, "#retry")
      refute has_element?(view, "#run-error")

      assert has_element?(
               view,
               "#show-run-details[aria-controls=run-details-dialog][aria-haspopup=dialog]"
             )

      assert has_element?(view, "dialog#run-details-dialog:not([open]) #close-run-details")
      assert has_element?(view, "#run-details-dialog #run-project", "acme/1")
      assert has_element?(view, "#run-details-dialog #run-timeline")
      refute has_element?(view, "#run-sidebar")
      assert has_element?(view, "#run-repository", project.repo.name)
      refute has_element?(view, "#run-pr-link")
      assert has_element?(view, "#run-attempt", "1")
      refute has_element?(view, "#run-attempts a")
      assert has_element?(view, "#run-workspace", "/tmp/ws/shop-5")

      assert has_element?(view, "#prompt label[for=prompt-text]")
      assert has_element?(view, "#prompt textarea#prompt-text:not([disabled])")
      refute has_element?(view, "#prompt-hint")
      assert has_element?(view, "#prompt-submit")
      assert has_element?(view, "#prompt-stop")
    end

    test "a run without an issue link or workspace says so", %{conn: conn, project: project} do
      run = run_fixture(project, "shop-6", %{status: :waiting_for_input})
      {:ok, view, _html} = live(conn, ~p"/runs/#{run.id}")
      refute has_element?(view, "#open-issue")
      assert has_element?(view, "#run-workspace", "Not created yet")
    end

    test "a failed run that got to work offers Continue beside Retry", %{
      conn: conn,
      project: project
    } do
      never_ran = run_fixture(project, "shop-30", %{status: :failed, error: "no workspace"})
      {:ok, view, _html} = live(conn, ~p"/runs/#{never_ran.id}")
      refute has_element?(view, "#continue")

      models = %{"head" => %{"providerID" => "faux", "id" => "faux-1"}}
      ran = run_fixture(project, "shop-31", %{status: :running, models: models})
      {:ok, failed} = Runs.fail(ran, %{error: "model_error: provider overloaded"})
      {:ok, view, _html} = live(conn, ~p"/runs/#{failed.id}")

      assert has_element?(view, "#retry")
      assert has_element?(view, "#continue-submit")
      refute has_element?(view, "#continue textarea[required]")

      # Without its workspace the run cannot go on; saying so leaves it as it was.
      view |> form("#continue", %{"text" => ""}) |> render_submit()
      assert render(view) =~ "The original workspace is unavailable"
      assert has_element?(view, "#run-status[data-status=failed]")
    end

    test "an aborted run withdraws the question it waited on and offers Continue", %{
      conn: conn,
      project: project
    } do
      models = %{"head" => %{"providerID" => "faux", "id" => "faux-1"}}
      run = run_fixture(project, "shop-32", %{status: :waiting_for_input, models: models})
      {:ok, _} = Runs.upsert_question(run.id, "q1", "Which way?")
      {:ok, answered} = Runs.upsert_question(run.id, "q0", "Before?")
      {:ok, _} = Runs.answer_question(answered, "this way")

      {:ok, view, _html} = live(conn, ~p"/runs/#{run.id}")
      assert has_element?(view, "#question-q1")

      {:ok, _} = Runs.abort(run)

      refute has_element?(view, "#question-q1")
      assert has_element?(view, "#continue-submit")
      assert [%{qid: "q0"}] = Runs.list_questions(run.id)
    end

    test "a failed run: the error banner, Retry, and the other attempts", %{
      conn: conn,
      project: project
    } do
      first = run_fixture(project, "shop-7", %{status: :failed, error: "boom"})

      second =
        run_fixture(project, "shop-7", %{status: :failed, error: "Tests failed.\nexit 2"})

      other_issue = run_fixture(project, "shop-8", %{status: :failed, error: "boom"})

      {:ok, view, _html} = live(conn, ~p"/runs/#{second.id}")

      assert has_element?(view, "#run-status[data-status=failed]")
      assert has_element?(view, "#run-error[role=alert]")
      # Line breaks are kept.
      assert view |> element("#run-error-text") |> render() =~ "Tests failed.\nexit 2"
      assert has_element?(view, "#retry")
      refute has_element?(view, "#abort")
      refute has_element?(view, "#confirm-abort")
      refute has_element?(view, "#prompt-bar")
      assert has_element?(view, "#run-workspace", "Removed")

      assert has_element?(view, "#run-attempt", "2")
      assert has_element?(view, "#attempt-#{first.id} a[href='/runs/#{first.id}']", first.id)
      assert has_element?(view, "#attempt-#{first.id} [data-status=failed]")
      refute has_element?(view, "#attempt-#{second.id}")
      refute has_element?(view, "#attempt-#{other_issue.id}")

      {:ok, earlier, _} = live(conn, ~p"/runs/#{first.id}")
      refute has_element?(earlier, "#retry")

      # A retry is another attempt, listed as soon as it is there.
      {:ok, third} = Runs.create_run(project, "shop-7", snapshot("shop-7"))

      eventually(fn ->
        assert has_element?(view, "#attempt-#{third.id} [data-status=picked_up]")
        refute has_element?(view, "#retry")
      end)
    end

    test "a completed run links its pull request from the header and offers no retry", %{
      conn: conn,
      project: project
    } do
      run =
        run_fixture(project, "shop-9", %{
          status: :completed,
          pr_url: "https://github.com/acme/shop/pull/221"
        })

      {:ok, view, _html} = live(conn, ~p"/runs/#{run.id}")

      assert has_element?(
               view,
               "#run-header a#run-pr-link[href='https://github.com/acme/shop/pull/221']",
               "PR #221"
             )

      refute has_element?(view, "#retry")
      refute has_element?(view, "#abort")
      assert has_element?(view, "#prompt-hint", "same pull request")
    end

    test "shadow audit shows suggestions alongside unchanged chosen routing", %{
      conn: conn,
      project: project
    } do
      issue =
        snapshot("shop-91", "Root", %{
          "subtasks" => [snapshot("shop-92"), snapshot("shop-93", "Small", %{"size" => "S"})]
        })

      models = Map.new(~w(head low medium high), &{&1, %{"providerID" => "test", "id" => &1}})

      run =
        run_fixture(project, "shop-91", %{status: :running, issue_snapshot: issue, models: models})

      explicit = %{
        "status" => "explicit",
        "complexity" => "low",
        "reason" => "Explicit Size: S",
        "provider" => nil,
        "model" => nil,
        "latency_ms" => 0
      }

      suggested = %{
        "status" => "suggested",
        "complexity" => "low",
        "reason" => "Tiny change",
        "provider" => "audit",
        "model" => "judge",
        "confidence" => 0.82,
        "probabilities" => [%{"value" => "low", "probability" => 0.82}],
        "latency_ms" => 12
      }

      {:ok, _} =
        Runs.set_classifications(run, %{classifications: %{"#92" => suggested, "#93" => explicit}})

      {:ok, view, _} = live(conn, ~p"/runs/#{run.id}")

      assert has_element?(
               view,
               "#run-details-dialog details#classification-audit:not([open]) > summary"
             )

      assert has_element?(view, "[data-issue-key='#91']", "test/head")
      assert has_element?(view, "[data-issue-key='#92']", "test/high")
      assert has_element?(view, "[data-issue-key='#92']", "suggested · low")
      assert has_element?(view, "[data-issue-key='#92'] [data-confidence]", "82%")
      assert has_element?(view, "[data-issue-key='#92']", "audit/judge")
      assert has_element?(view, "[data-issue-key='#93']", "test/low")
      assert has_element?(view, "[data-issue-key='#93']", "explicit · low")
      refute has_element?(view, "[data-issue-key='#93']", "—/—")
    end
  end

  describe "models" do
    defp answer_on(run, sid, role, id, model) do
      update(run.id, sid, role, [
        reply(id, [text("Done.")], System.unique_integer([:positive]), %{"model" => model})
      ])
    end

    test "the details name the head model and its variant once it is chosen", %{
      conn: conn,
      project: project
    } do
      models = %{"head" => %{"providerID" => "faux", "id" => "faux-1", "variant" => "high"}}
      run = run_fixture(project, "shop-20", %{status: :running, models: models})
      plain = %{"head" => %{"providerID" => "faux", "id" => "faux-2"}}
      other = run_fixture(project, "shop-21", %{status: :running, models: plain})
      unprovisioned = run_fixture(project, "shop-22")

      {:ok, view, _html} = live(conn, ~p"/runs/#{run.id}")
      assert has_element?(view, "#run-model-label", "Head model")
      assert has_element?(view, "#run-model-id", "faux/faux-1")
      assert has_element?(view, "#run-model-variant", "high")

      {:ok, view, _html} = live(conn, ~p"/runs/#{other.id}")
      assert has_element?(view, "#run-model-id", "faux/faux-2")
      refute has_element?(view, "#run-model-variant")

      {:ok, view, _html} = live(conn, ~p"/runs/#{unprovisioned.id}")
      refute has_element?(view, "#run-model-id")
    end

    test "a subagent's tab and the details name the model its conversation ran on", %{
      conn: conn,
      project: project
    } do
      models = %{"head" => %{"providerID" => "faux", "id" => "faux-1"}}
      run = run_fixture(project, "shop-23", %{status: :running, models: models})
      answer_on(run, "ses_h", "head", "msg_1", %{"providerID" => "faux", "id" => "faux-1"})

      small = %{"providerID" => "faux", "id" => "faux-small", "variant" => "low"}
      answer_on(run, "ses_a", "sub:Small task", "msg_1", small)
      update(run.id, "ses_a", "sub:Small task", [idle("msg_2", "succeeded", 1_000_000_000_000)])

      {:ok, view, _html} = live(conn, ~p"/runs/#{run.id}")
      assert has_element?(view, "#tab-ses_a[title='Done · faux/faux-small · low']")
      assert has_element?(view, "#tab-ses_h[title='Working']")
      assert has_element?(view, "#run-model-id", "faux/faux-1")

      view |> element("#tab-ses_a") |> render_click()
      assert has_element?(view, "#run-model-label", "Model")
      assert has_element?(view, "#run-model-id", "faux/faux-small")
      assert has_element?(view, "#run-model-variant", "low")

      # A subagent that starts while the page is open is named with its first answer.
      update(run.id, "ses_b", "sub:Large task", [], live_state(%{"busy" => true}))
      assert has_element?(view, "#tab-ses_b[title=Working]")
      view |> element("#tab-ses_b") |> render_click()
      refute has_element?(view, "#run-model-id")

      answer_on(run, "ses_b", "sub:Large task", "msg_1", %{
        "providerID" => "faux",
        "id" => "faux-large"
      })

      assert has_element?(view, "#tab-ses_b[title='Working · faux/faux-large']")
      assert has_element?(view, "#run-model-id", "faux/faux-large")

      view |> element("#tab-ses_h") |> render_click()
      assert has_element?(view, "#run-model-label", "Head model")
      assert has_element?(view, "#run-model-id", "faux/faux-1")
    end
  end

  describe "conversation tabs" do
    defp last(run, sid, role, message), do: update(run.id, sid, role, [message])

    defp ending(:user), do: user("msg_1", "Go", 1)
    defp ending(:tools), do: reply("msg_1", [], 1, %{"finish" => "tool-calls"})

    defp ending(:error),
      do: reply("msg_1", [], 1, %{"finish" => "error", "error" => %{"message" => "x"}})

    defp ending(:idle), do: idle("msg_1", "succeeded", 1)
    defp ending(:failed), do: idle("msg_1", "failed", 1)

    test "each tab's state follows the run's status and how its conversation ended", %{
      conn: conn,
      project: project
    } do
      for {status, conversations, states} <- [
            {:running, [{"head", :user}, {"sub:a", :idle}, {"sub:b", :tools}],
             ["working", "done", "working"]},
            {:waiting_for_input, [{"head", :tools}], ["waiting"]},
            {:completed, [{"head", :idle}, {"sub:a", :tools}], ["review", "done"]},
            {:failed, [{"head", :idle}, {"sub:a", :error}, {"sub:b", :failed}, {"sub:c", :idle}],
             ["failed", "failed", "failed", "done"]},
            # Earlier attempts of a subagent are over; one that ended in an error failed.
            {:running, [{"head", :user}, {"sub:a", :tools}, {"sub:a", :error}, {"sub:a", :tools}],
             ["working", "done", "failed", "working"]}
          ] do
        run =
          run_fixture(project, "shop-#{System.unique_integer([:positive])}", %{status: status})

        for {{role, ending}, n} <- Enum.with_index(conversations, 1),
            do: last(run, "ses_#{n}", role, ending(ending))

        {:ok, view, _html} = live(conn, ~p"/runs/#{run.id}")

        for {state, n} <- Enum.with_index(states, 1) do
          assert has_element?(view, "#tab-ses_#{n}[data-state=#{state}]"), "#{status} tab #{n}"
          assert has_element?(view, "#tab-ses_#{n} [data-pulse]") == (state == "working")
        end
      end
    end

    test "the states change with the messages, the live state and the run's status", %{
      conn: conn,
      project: project
    } do
      run = run_fixture(project, "shop-45", %{status: :running})
      last(run, "ses_1", "head", ending(:user))
      last(run, "ses_2", "sub:a", ending(:user))

      {:ok, view, _html} = live(conn, ~p"/runs/#{run.id}")
      assert has_element?(view, "#tab-ses_2[data-state=working]")

      last(run, "ses_2", "sub:a", idle("msg_2", "succeeded", 2))
      assert has_element?(view, "#tab-ses_2[data-state=done]")

      update(run.id, "ses_2", "sub:a", [], live_state(%{"busy" => true}))
      assert has_element?(view, "#tab-ses_2[data-state=working]")
      last(run, "ses_2", "sub:a", idle("msg_3", "failed", 3))
      assert has_element?(view, "#tab-ses_2[data-state=failed]")

      {:ok, _run} = Runs.wait_for_input(run)
      eventually(fn -> assert has_element?(view, "#tab-ses_1[data-state=waiting]") end)
    end
  end

  describe "status history" do
    test "the timeline lists every status the run has had, and grows as it changes", %{
      conn: conn,
      project: project
    } do
      run = run_fixture(project, "shop-30", %{status: :running})
      {:ok, view, _html} = live(conn, ~p"/runs/#{run.id}")

      entry = &"#run-timeline-entries > li:nth-child(#{&1})[data-status=#{&2}]"
      assert has_element?(view, entry.(1, :picked_up))
      assert has_element?(view, entry.(2, :provisioning))
      assert has_element?(view, entry.(3, :running) <> ":last-child time[datetime]")
      refute has_element?(view, "#run-failed-line")

      {:ok, _waiting} = Runs.wait_for_input(run)

      eventually(fn ->
        assert has_element?(view, entry.(4, :waiting_for_input) <> ":last-child")
      end)

      {:ok, _failed} = Runs.fail(Runs.get_run!(run.id), %{error: "boom"})

      eventually(fn ->
        assert has_element?(view, entry.(5, :failed) <> ":last-child")
        assert has_element?(view, "#run-failed-line time[datetime]")
      end)
    end

    test "the head conversation of a failed run ends with the status change", %{
      conn: conn,
      project: project
    } do
      run = run_fixture(project, "shop-31", %{status: :running})
      last(run, "ses_1", "head", ending(:tools))
      last(run, "ses_2", "sub:a", ending(:tools))

      {:ok, _failed} = Runs.fail(run, %{error: "boom"})
      {:ok, view, _html} = live(conn, ~p"/runs/#{run.id}")

      assert has_element?(view, "#transcript + #run-failed-line")
      view |> element("#tab-ses_2") |> render_click()
      refute has_element?(view, "#run-failed-line")
      view |> element("#tab-ses_1") |> render_click()
      assert has_element?(view, "#run-failed-line")
    end
  end
end
