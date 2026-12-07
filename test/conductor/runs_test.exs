defmodule Conductor.RunsTest do
  use Conductor.DataCase, async: false
  import Conductor.Fixtures
  alias Conductor.Runs

  @idle %{"busy" => false, "streaming" => nil, "output" => %{}, "inbox" => []}

  describe "runs" do
    test "create_run numbers attempts and broadcasts to both topics with the project loaded" do
      project = project_fixture()
      Runs.subscribe()
      Runs.subscribe("SHOP-1-1")

      {:ok, first} = Runs.create_run(project, "SHOP-1", snapshot("SHOP-1"))
      assert %{id: "SHOP-1-1", attempt: 1, status: :picked_up} = first
      project_id = project.id

      for _ <- 1..2,
          do: assert_receive({:run_updated, %{id: "SHOP-1-1", project: %{id: ^project_id}}})

      {:ok, second} = Runs.create_run(project, "SHOP-1", snapshot("SHOP-1"))
      assert second.id == "SHOP-1-2"
      assert [%{id: "SHOP-1-2"} | _] = Runs.filter_runs(:all)
      assert Runs.get_run!(first.id).project.repo.id == project.repo.id
      assert Runs.get_run("missing") == nil
      assert Runs.open_issue_keys(["SHOP-1", "SHOP-2"]) == ["SHOP-1"]
    end

    test "other_attempts lists the other runs of the same issue, the first attempt first" do
      project = project_fixture()
      first = run_fixture(project, "SHOP-1", %{status: :failed})
      second = run_fixture(project, "SHOP-1", %{status: :failed})
      third = run_fixture(project, "SHOP-1", %{status: :running})
      run_fixture(project, "SHOP-2")

      assert Enum.map(Runs.other_attempts(second), & &1.id) == [first.id, third.id]
    end

    test "next_queued takes the highest priority, the oldest among equals, unranked last" do
      project = project_fixture()

      for {n, rank} <- [{1, 2}, {2, nil}, {3, 0}, {4, 0}] do
        key = "shop-#{n}"
        {:ok, _} = Runs.create_run(project, key, snapshot(key, "T", %{"priority_rank" => rank}))
      end

      order =
        for _ <- 1..4 do
          run = Runs.next_queued()
          {:ok, _} = Runs.fail(run)
          run.issue_key
        end

      assert order == ["shop-3", "shop-4", "shop-1", "shop-2"]
      assert Runs.next_queued() == nil
    end

    test "a run waiting for a human does not hold a slot" do
      project = project_fixture()

      for {key, status} <- [
            {"SHOP-1", :provisioning},
            {"SHOP-2", :running},
            {"SHOP-3", :handing_off},
            {"SHOP-4", :waiting_for_input},
            {"SHOP-5", :picked_up}
          ],
          do: run_fixture(project, key, %{status: status})

      assert Runs.active_count() == 3
    end

    test "illegal transitions and stale structs cannot change a terminal run" do
      run = run_fixture(project_fixture(), "SHOP-21", %{status: :running})
      assert {:error, %Ash.Error.Invalid{}} = Runs.complete(run)

      {:ok, settled} = Runs.settle(run, %{outcome: "completed"})
      {:ok, _} = Runs.complete(settled)
      # `run` still says :running; the write is checked against the database.
      assert {:error, %Ash.Error.Invalid{}} = Runs.wait_for_input(run)
      assert {:error, %Ash.Error.Invalid{}} = Runs.fail(run, %{error: "late failure"})
      assert Runs.get_run!(run.id).status == :completed
    end
  end

  describe "set_run_state/3" do
    test "moves a run between running and waiting, ignoring duplicates, stale states and unknown runs" do
      run = run_fixture(project_fixture(), "SHOP-22", %{status: :running})
      Runs.subscribe(run.id)

      assert :ok = Runs.set_run_state(run.id, :running)
      refute_received {:run_updated, _}
      assert :ok = Runs.set_run_state(run.id, :waiting_for_input)
      assert_receive {:run_updated, %{status: :waiting_for_input}}
      assert :ok = Runs.set_run_state(run.id, :waiting_for_input)
      refute_received {:run_updated, _}

      {:ok, _} = Runs.fail(Runs.get_run!(run.id), %{error: "original"})
      assert_receive {:run_updated, %{status: :failed}}
      assert :ok = Runs.set_run_state(run.id, :running)
      assert :ok = Runs.set_run_state("missing", :running)
      assert %{status: :failed, error: "original"} = Runs.get_run!(run.id)
      refute_received {:run_updated, _}
    end

    test "keeps a status stored since the runner gave its own" do
      run = run_fixture(project_fixture(), "SHOP-23", %{status: :running})
      asked_at = DateTime.add(DateTime.utc_now(:second), -1, :second)
      # The runner opened a question after it answered.
      assert :ok = Runs.set_run_state(run.id, :waiting_for_input)

      assert :ok = Runs.set_run_state(run.id, :running, asked_at)
      assert %{status: :waiting_for_input} = Runs.get_run!(run.id)

      # A status stored before the runner was asked is the runner's to change.
      assert :ok = Runs.set_run_state(run.id, :running, DateTime.add(asked_at, 2, :second))
      assert %{status: :running} = Runs.get_run!(run.id)
    end
  end

  describe "status_history/1" do
    test "keeps every status of a run through its lifecycle, in order and with its time" do
      {:ok, run} = Runs.create_run(project_fixture(), "SHOP-30", snapshot("SHOP-30"))
      {:ok, run} = Runs.pump(run)
      {:ok, run} = Runs.provision_end(run)
      assert :ok = Runs.set_run_state(run.id, :waiting_for_input)
      assert :ok = Runs.set_run_state(run.id, :running)
      {:ok, run} = Runs.settle(Runs.get_run!(run.id), %{outcome: "completed", summary: "Done"})
      {:ok, run} = Runs.complete(run, %{pr_url: "https://github.com/acme/shop/pull/7"})

      history = Runs.status_history(run.id)

      assert Enum.map(history, & &1.status) ==
               ~w(picked_up provisioning running waiting_for_input running handing_off completed)a

      times = Enum.map(history, & &1.at)
      assert times == Enum.sort(times, DateTime)
    end

    test "only a change of status adds to it" do
      run = run_fixture(project_fixture(), "SHOP-34", %{status: :running, workspace_path: "/t"})
      {:ok, run} = Runs.set_branch(run, %{branch: "conductor/shop-34"})
      {:ok, run} = Runs.clear_workspace(run)
      assert {:error, %Ash.Error.Invalid{}} = Runs.complete(run)
      :ok = Runs.set_run_state(run.id, :running)

      assert Enum.map(Runs.status_history(run.id), & &1.status) ==
               ~w(picked_up provisioning running)a

      assert Runs.status_history("missing") == []
    end
  end

  describe "questions" do
    test "replays keep the original text and answer, and every write is broadcast" do
      run = run_fixture(project_fixture(), "SHOP-1")
      Runs.subscribe(run.id)
      form = %{"id" => "frm_1", "fields" => [%{"key" => "q0", "title" => "Which?"}]}
      {:ok, question} = Runs.upsert_question(run.id, "frm_1", "original", form)
      assert_receive {:question, %{qid: "frm_1", answer: nil, form: ^form}}
      {:ok, _} = Runs.answer_question(question, "yes")
      assert_receive {:question, %{qid: "frm_1", answer: "yes"}}

      assert {:ok, %{id: id, text: "original", answer: "yes"}} =
               Runs.upsert_question(run.id, "frm_1", "replaced")

      assert_receive {:question, %{id: ^id}}
      assert id == question.id

      assert {:error, :unknown_run} = Runs.upsert_question("missing", "frm_1", "x")
      refute_receive {:question, _}
    end

    test "sync_questions marks answered ones, adds missing ones and withdraws vanished ones" do
      run = run_fixture(project_fixture(), "SHOP-1")
      Runs.subscribe(run.id)
      {:ok, _} = Runs.upsert_question(run.id, "q1", "Known?")
      {:ok, _} = Runs.upsert_question(run.id, "frm_gone", "Gone?", %{"id" => "frm_gone"})

      assert :ok =
               Runs.sync_questions(run.id, [
                 %{qid: "q1", text: "Known?", answered: true, form: nil},
                 %{qid: "q2", text: "New?", answered: false, form: nil}
               ])

      assert [%{qid: "q1", answered_at: %DateTime{}}, %{qid: "q2", answered_at: nil}] =
               Runs.list_questions(run.id)

      assert_receive {:question_withdrawn, %{qid: "frm_gone"}}
    end

    test "sync_questions keeps a question stored since the runner was asked" do
      run = run_fixture(project_fixture(), "SHOP-1")
      Runs.subscribe(run.id)
      asked_at = DateTime.utc_now(:second)
      # Opened by the runner after it answered, so not among the questions it gave.
      {:ok, _} = Runs.upsert_question(run.id, "frm_new", "New?", %{"id" => "frm_new"})

      assert :ok = Runs.sync_questions(run.id, [], asked_at)

      assert [%{qid: "frm_new", answered_at: nil}] = Runs.list_questions(run.id)
      refute_receive {:question_withdrawn, _}
    end
  end

  describe "record_feed/4" do
    @messages "test/support/opencode_messages.json" |> File.read!() |> JSON.decode!()

    defp feed(run, event, conversation \\ "ses_head", role \\ "head"),
      do: Runs.record_feed(run.id, conversation, role, event)

    defp message(id, type, created, extra \\ %{}),
      do: Map.merge(%{"id" => id, "type" => type, "time" => %{"created" => created}}, extra)

    test "stores opencode messages by id and broadcasts the event" do
      run = run_fixture(project_fixture(), "SHOP-1")
      Runs.subscribe(run.id)
      event = %{"type" => "snapshot", "messages" => @messages, "live" => @idle}

      feed(run, event)
      assert_receive {:agent_event, %{conversation: "ses_head", role: "head", event: ^event}}

      events = Runs.list_events(run.id, "ses_head")
      assert Enum.map(events, & &1.entry) == Enum.map(@messages, & &1["id"])
      assert [%{kind: "user", role: "head"} | _] = events
      assert List.last(events).kind == "idle"
      refute_received {:run_updated, _}
    end

    test "an update without messages is broadcast and persists nothing" do
      run = run_fixture(project_fixture(), "CODE-1")
      Runs.subscribe(run.id)
      event = %{"type" => "update", "live" => %{@idle | "busy" => true}}

      feed(run, event)
      assert_receive {:agent_event, %{conversation: "ses_head", event: ^event}}
      assert Runs.list_events(run.id) == []
    end

    test "messages and notes are ordered by conversation, time and id" do
      run = run_fixture(project_fixture(), "SHOP-1")

      for {id, type, created} <- [
            {"msg_2", "assistant", 20},
            {"msg_1", "user", 10},
            {"msg_3", "idle", 30}
          ],
          do: feed(run, %{"type" => "update", "messages" => [message(id, type, created)]})

      Runs.record_note(run.id, "finished", %{"text" => "Finished"})

      assert Enum.map(Runs.list_events(run.id, "ses_head"), & &1.entry) == [
               "msg_1",
               "msg_2",
               "msg_3"
             ]

      assert "n:finished" in Enum.map(Runs.list_events(run.id), & &1.entry)
    end

    test "conversations are listed in the order they started" do
      run = run_fixture(project_fixture(), "SHOP-1")

      feed(
        run,
        %{"type" => "update", "messages" => [message("msg_s", "user", 5)]},
        "ses_sub",
        "sub:#7"
      )

      feed(run, %{"type" => "update", "messages" => [message("msg_h", "user", 10)]})
      Runs.record_note(run.id, "finished", %{"text" => "Finished"})

      assert Runs.conversations(run.id) == [
               {"ses_sub", "sub:#7"},
               {"ses_head", "head"},
               {"conductor", "conductor"}
             ]
    end

    test "a changed message replaces the stored one in place" do
      run = run_fixture(project_fixture(), "SHOP-1")
      # More than one insert chunk of 100.
      messages = for n <- 1..201, do: message("msg_#{n}", "assistant", n, %{"content" => []})

      feed(run, %{"type" => "snapshot", "messages" => messages, "live" => @idle})
      before = Runs.list_events(run.id, "ses_head")

      done = Enum.map(messages, &Map.put(&1, "finish", "stop"))
      feed(run, %{"type" => "update", "messages" => done})
      after_update = Runs.list_events(run.id, "ses_head")

      assert length(after_update) == 201
      assert Enum.map(after_update, & &1.id) == Enum.map(before, & &1.id)
      assert Enum.map(after_update, & &1.position) == Enum.to_list(1..201)
      assert Enum.all?(after_update, &(&1.payload["finish"] == "stop"))
    end

    test "invalid transcript rows are logged and dropped without raising" do
      run = run_fixture(project_fixture(), "SHOP-12")

      assert ExUnit.CaptureLog.capture_log(fn ->
               feed(run, %{
                 "type" => "snapshot",
                 "messages" => [%{"id" => "msg_1", "type" => nil}]
               })
             end) =~ "dropping transcript events"

      assert Runs.list_events(run.id) == []
    end

    test "how each conversation ended, and its last compaction failure" do
      run = run_fixture(project_fixture(), "COMPACT-1", %{status: :running})
      feed(run, %{"type" => "update", "messages" => [message("msg_1", "user", 1)]})
      assert Runs.conversation_ends(run.id) == %{"ses_head" => :working}

      failed = %{
        "status" => "failed",
        "reason" => "auto",
        "error" => %{"message" => "Provider unavailable"}
      }

      feed(run, %{"type" => "update", "messages" => [message("msg_2", "compaction", 2, failed)]})
      assert Runs.compaction_failures(run.id) == %{"ses_head" => "Provider unavailable"}

      completed = %{"status" => "completed", "reason" => "auto"}

      feed(run, %{
        "type" => "update",
        "messages" => [message("msg_3", "compaction", 3, completed)]
      })

      assert Runs.compaction_failures(run.id) == %{}

      feed(run, %{
        "type" => "update",
        "messages" => [message("msg_4", "idle", 4, %{"outcome" => "succeeded"})]
      })

      feed(
        run,
        %{
          "type" => "update",
          "messages" => [message("msg_5", "idle", 5, %{"outcome" => "failed"})]
        },
        "ses_sub",
        "sub:x"
      )

      assert Runs.conversation_ends(run.id) == %{"ses_head" => :ended, "ses_sub" => :error}
    end

    test "conversation_models/1 reads each conversation's model from its first answer" do
      run = run_fixture(project_fixture(), "SHOP-60")

      answer = fn conversation, role, id, created, model ->
        message = message(id, "assistant", created, %{"model" => model})
        feed(run, %{"type" => "update", "messages" => [message]}, conversation, role)
      end

      faux = %{"providerID" => "faux", "id" => "faux-1"}
      answer.("ses_head", "head", "msg_2", 2, Map.put(faux, "variant", "high"))
      answer.("ses_head", "head", "msg_5", 5, %{faux | "id" => "faux-later"})
      answer.("ses_a", "sub:#7", "msg_3", 3, %{faux | "id" => "faux-small"})
      answer.("ses_b", "sub:#8", "msg_4", 4, nil)

      assert Runs.conversation_models(run.id) == %{
               "ses_head" => %{"providerID" => "faux", "id" => "faux-1", "variant" => "high"},
               "ses_a" => %{"providerID" => "faux", "id" => "faux-small"}
             }
    end
  end

  describe "filter_runs/2" do
    setup do
      project = project_fixture()
      run_fixture(project, "shop-1", %{status: :running})
      run_fixture(project, "shop-2", %{status: :provisioning})
      run_fixture(project, "shop-3", %{status: :failed, error: "boom"})

      run_fixture(project, "shop-4", %{
        status: :completed,
        issue_snapshot: snapshot("shop-4", "Reset 100% of the Cache_keys")
      })

      :ok
    end

    test "filters by status group and counts the whole group" do
      assert ["shop-2-1", "shop-1-1"] = Enum.map(Runs.filter_runs(:running), & &1.id)
      assert [%{id: "shop-3-1"}] = Runs.filter_runs(:failed)

      assert %{all: 4, running: 2, failed: 1, completed: 1, merged: 0, waiting: 0, picked_up: 0} =
               Runs.group_counts()
    end

    test "matches id and summary case-insensitively, taking wildcards literally" do
      assert [%{id: "shop-3-1"}] = Runs.filter_runs(:all, "SHOP-3")
      assert [%{id: "shop-4-1"}] = Runs.filter_runs(:all, "cache_KEYS")
      assert [%{id: "shop-4-1"}] = Runs.filter_runs(:all, "100%")
      assert [] = Runs.filter_runs(:all, "cache%keys")
      assert [] = Runs.filter_runs(:failed, "cache")
      assert Runs.count_runs(:all, "fix the thing") == 3
    end

    test "matches?/3 agrees with the query" do
      for group <- Runs.status_groups(), text <- ["", "shop-3", "CACHE_keys", "nope"] do
        expected = Runs.filter_runs(group, text) |> Enum.map(& &1.id) |> Enum.sort()

        actual =
          Runs.filter_runs(:all)
          |> Enum.filter(&Runs.matches?(&1, group, text))
          |> Enum.map(& &1.id)
          |> Enum.sort()

        assert actual == expected
      end
    end
  end
end
