defmodule Conductor.OpenCode.RunnerTest do
  use Conductor.DataCase, async: false
  import Conductor.Fixtures
  alias Conductor.FakeOpenCode, as: Fake
  alias Conductor.OpenCode.Runner
  alias Conductor.Runs

  @cwd "/work/shop-issues/1"
  @models %{"head" => %{"providerID" => "faux", "id" => "faux-1", "variant" => "low"}}

  setup do
    Fake.start()
    run = run_fixture(project_fixture(), "SHOP-1", %{status: :running})
    Runs.subscribe(run.id)
    %{run: run, head: Fake.head(run.id)}
  end

  defp start_runner, do: start_supervised!({Runner, forward_to: self()}, id: Runner)

  # Lets the runner handle what it was sent before the test looks.
  defp sync, do: _ = Runner.runs()

  test "starts a run as its own session, once", %{run: run, head: head} do
    start_runner()
    assert {:ok, :running} = Runner.start_run(run.id, @cwd, "Implement #1 [fake:hang]", @models)
    assert {:ok, :running} = Runner.start_run(run.id, @cwd, "Implement #1 [fake:hang]", @models)

    assert [session] = Fake.requests("POST", "/api/session")
    assert session["id"] == head
    assert session["agent"] == "conductor"
    assert session["model"] == @models["head"]
    assert session["location"] == %{"directory" => @cwd}

    assert [%{"text" => "Implement #1 [fake:hang]"}] =
             Fake.requests("POST", "/api/session/#{head}/prompt")

    sync()
    assert %{status: :running} = Runner.runs()[run.id]
    assert [%{entry: "msg_start" <> _, kind: "user", role: "head"}] = Runs.list_events(run.id)
  end

  test "settles a run on its verdict", %{run: run, head: head} do
    start_runner()
    run_id = run.id
    {:ok, _} = Runner.start_run(run_id, @cwd, "Implement #1", @models)

    assert_receive {:run_settled, ^run_id, %{outcome: "completed", error: nil, summary: summary}}
    assert summary =~ "DONE"
    assert_receive {:agent_event, %{conversation: ^head, role: "head"}}

    sync()
    assert ~w(user assistant idle) == Enum.map(Runs.list_events(run_id), & &1.kind)
    assert %{status: :settled, settled: %{outcome: "completed"}} = Runner.runs()[run_id]

    {:ok, _} = Runner.start_run(run_id, @cwd, "again", @models)
    assert [_] = Fake.requests("POST", "/api/session/#{head}/prompt")
  end

  test "reads only new messages, and reads a message being written again until it completes", %{
    run: run,
    head: head
  } do
    start_runner()
    {:ok, _} = Runner.start_run(run.id, @cwd, "Implement #1 [fake:hang]", @models)
    sync()

    writing =
      Fake.assistant("Half", %{
        "id" => "msg_writing",
        "time" => %{"created" => 1},
        "content" => []
      })

    Fake.append(head, [writing])
    sync()

    # The first read starts at the beginning; the next one goes on after the last message read.
    path = "/api/session/#{head}/message"
    assert [%{"order" => "asc"} = first, %{"cursor" => cursor} | _] = Fake.requests("GET", path)
    refute Map.has_key?(first, "cursor")
    assert %{"id" => "msg_start" <> _} = cursor |> Base.url_decode64!() |> JSON.decode!()

    done =
      %{writing | "time" => %{"created" => 1, "completed" => 2}}
      |> Map.put("content", [%{"type" => "text", "text" => "Whole"}])

    Fake.put_message(head, done)
    sync()
    assert [_ | _] = Fake.requests("GET", "#{path}/msg_writing")

    assert %{payload: %{"content" => [%{"text" => "Whole"}]}} =
             Enum.find(Runs.list_events(run.id), &(&1.entry == "msg_writing"))

    # Completed, it is not read by id again.
    reads = length(Fake.requests("GET", "#{path}/msg_writing"))
    Fake.append(head, [Fake.assistant("More")])
    sync()
    assert length(Fake.requests("GET", "#{path}/msg_writing")) == reads
    assert length(Runs.list_events(run.id)) == 3
  end

  test "after reconnecting, tracks subagents it missed the start of", %{run: run, head: head} do
    runner = start_runner()
    {:ok, _} = Runner.start_run(run.id, @cwd, "Implement #1 [fake:hang]", @models)

    # Created while the event stream was down: no session.created reaches the runner.
    # So is the subagent's own subagent, and an unrelated session of the server.
    child = %{"id" => "ses_missed", "parentID" => head, "title" => "Subtask #2"}
    grandchild = %{"id" => "ses_missed_2", "parentID" => "ses_missed", "title" => "Subtask #3"}
    other = %{"id" => "ses_other", "parentID" => "ses_elsewhere", "title" => "Not ours"}

    Fake.update(fn state ->
      sessions =
        Map.merge(state.sessions, %{
          "ses_missed" => child,
          "ses_missed_2" => grandchild,
          "ses_other" => other
        })

      %{state | sessions: sessions}
    end)

    Fake.put_messages("ses_missed", [Fake.user("msg_sub", "Implement #2")])
    sync()
    assert Runner.run_of_session("ses_missed") == nil
    listed = length(Fake.requests("GET", "/api/session"))

    send(runner, :reconnect)
    assert Runner.run_of_session("ses_missed") == run.id
    assert Runner.run_of_session("ses_missed_2") == run.id
    assert Runner.run_of_session("ses_other") == nil
    assert ["sub:Subtask #2"] = for({"ses_missed", role} <- Runs.conversations(run.id), do: role)

    # Only the run's own sessions were asked for their children; the server's list was not read whole. A next page
    # carries only the cursor, which holds the filter.
    assert Fake.requests("GET", "/api/session")
           |> Enum.drop(listed)
           |> Enum.all?(&(is_map_key(&1, "parentID") or is_map_key(&1, "cursor")))
  end

  test "waits when the server cannot say whether subagents still work", %{run: run, head: head} do
    runner = start_runner()
    run_id = run.id
    {:ok, _} = Runner.start_run(run_id, @cwd, "Implement #1 [fake:hang]", @models)

    Fake.update(&(&1 |> Map.put(:active_fails, true) |> Map.put(:active, MapSet.new())))
    Fake.append(head, [Fake.assistant("Started the subagents."), Fake.idle()])
    Fake.emit(head, "session.execution.succeeded", %{"sessionID" => head})
    sync()
    refute_received {:run_settled, _, _}
    assert Runs.list_questions(run_id) == []

    Fake.update(&Map.put(&1, :active_fails, false))
    Fake.append(head, [Fake.assistant("All done.\n\nDONE"), Fake.idle()])
    send(runner, {:evaluate, run_id})
    assert_receive {:run_settled, ^run_id, %{outcome: "completed"}}
  end

  test "decides later when the server still lists a head whose execution ended", %{
    run: run,
    head: head
  } do
    start_runner()
    run_id = run.id
    {:ok, _} = Runner.start_run(run_id, @cwd, "Implement #1 [fake:hang]", @models)

    # The end event comes before the server drops the head from its active sessions.
    Fake.append(head, [Fake.assistant("All done.\n\nDONE"), Fake.idle()])
    Fake.emit(head, "session.execution.succeeded", %{"sessionID" => head})
    sync()
    refute_received {:run_settled, _, _}

    Fake.update(&%{&1 | active: MapSet.delete(&1.active, head)})
    assert_receive {:run_settled, ^run_id, %{outcome: "completed"}}, 5_000
  end

  test "decides again later when the head's messages cannot be read", %{run: run, head: head} do
    start_runner()
    run_id = run.id
    {:ok, _} = Runner.start_run(run_id, @cwd, "Implement #1 [fake:hang]", @models)
    sync()

    Fake.update(&(&1 |> Map.put(:messages_fail, true) |> Map.put(:active, MapSet.new())))
    Fake.append(head, [Fake.assistant("All done.\n\nDONE"), Fake.idle()])
    Fake.emit(head, "session.execution.succeeded", %{"sessionID" => head})
    sync()
    refute_received {:run_settled, _, _}

    # No event comes after the head's last one: the retry decides the run.
    Fake.update(&Map.put(&1, :messages_fail, false))
    assert_receive {:run_settled, ^run_id, %{outcome: "completed"}}, 5_000
  end

  test "looks for a question again when its form cannot be read", %{run: run} do
    start_runner()
    run_id = run.id
    Fake.update(&Map.put(&1, :forms_fail, true))
    {:ok, _} = Runner.start_run(run_id, @cwd, "Implement #1 [fake:ask]", @models)
    sync()
    assert Runs.list_questions(run_id) == []

    Fake.update(&Map.put(&1, :forms_fail, false))
    eventually(fn -> assert [%{qid: "frm_" <> _}] = Runs.list_questions(run_id) end)
  end

  test "does not answer a form by message when it cannot tell whether the form is open", %{
    run: run,
    head: head
  } do
    start_runner()
    run_id = run.id
    {:ok, _} = Runner.start_run(run_id, @cwd, "Implement #1 [fake:ask]", @models)
    sync()
    [%{qid: qid}] = Runs.list_questions(run_id)
    prompts = length(Fake.requests("POST", "/api/session/#{head}/prompt"))

    Fake.update(&Map.put(&1, :forms_fail, true))
    assert {:error, _} = Runner.answer(run_id, qid, %{"q0" => "Postgres"})
    assert length(Fake.requests("POST", "/api/session/#{head}/prompt")) == prompts
    assert %{status: :waiting_for_input} = Runner.runs()[run_id]

    Fake.update(&Map.put(&1, :forms_fail, false))
    assert :ok = Runner.answer(run_id, qid, %{"q0" => "Postgres"})
    assert_receive {:run_settled, ^run_id, %{outcome: "completed"}}
  end

  test "going on with a run aborted while it waited withdraws the open question", %{run: run} do
    start_runner()
    run_id = run.id
    {:ok, _} = Runner.start_run(run_id, @cwd, "Implement #1 [fake:ask]", @models)
    sync()
    assert [%{answered_at: nil}] = Runs.list_questions(run_id)

    assert :ok = Runner.abort(run_id)
    assert_receive {:run_settled, ^run_id, %{outcome: "failed", error: "aborted"}}

    assert {:ok, _} = Runner.resume(run_id, "Use Postgres and finish")
    assert_receive {:run_settled, ^run_id, %{outcome: "completed"}}
    assert Runs.list_questions(run_id) == []
  end

  test "reads a message being written again after a failed read, even once the execution ended",
       %{
         run: run,
         head: head
       } do
    start_runner()
    {:ok, _} = Runner.start_run(run.id, @cwd, "Implement #1 [fake:hang]", @models)

    writing =
      Fake.assistant("", %{"id" => "msg_writing", "time" => %{"created" => 1}, "content" => []})

    Fake.append(head, [writing])
    sync()

    # The message completes and the execution ends, but reading the message fails just then.
    done =
      Map.merge(writing, %{
        "time" => %{"created" => 1, "completed" => 2},
        "content" => [%{"type" => "text", "text" => "Whole"}]
      })

    Fake.update(&Map.put(&1, :message_fails, true))

    Fake.put_messages(
      head,
      Enum.map(Fake.messages(head), &if(&1["id"] == "msg_writing", do: done, else: &1)) ++
        [Fake.idle()]
    )

    Fake.emit(head, "session.step.ended", %{"sessionID" => head})
    sync()

    Fake.update(&Map.put(&1, :message_fails, false))
    Fake.emit(head, "session.step.ended", %{"sessionID" => head})
    sync()

    assert %{payload: %{"content" => [%{"text" => "Whole"}]}} =
             Enum.find(Runs.list_events(run.id), &(&1.entry == "msg_writing"))
  end

  test "leaves out a run whose start stopped before the prompt, so it can be started again", %{
    run: run,
    head: head
  } do
    session = %{
      "id" => head,
      "location" => %{"directory" => @cwd},
      "metadata" => %{
        "conductor" => %{"run_id" => run.id, "status" => "running", "models" => @models}
      }
    }

    Fake.update(&put_in(&1.sessions[head], session))
    start_runner()
    sync()
    assert Runner.runs()[run.id] == nil

    run_id = run.id
    assert {:ok, :running} = Runner.start_run(run_id, @cwd, "Implement #1", @models)
    assert [%{"id" => "msg_start" <> _}] = Fake.requests("POST", "/api/session/#{head}/prompt")
    assert_receive {:run_settled, ^run_id, %{outcome: "completed"}}
  end

  test "tries again to resume an interrupted session when the server does not take the prompt", %{
    run: run,
    head: head
  } do
    run_id = run.id

    session = %{
      "id" => head,
      "location" => %{"directory" => @cwd},
      "metadata" => %{
        "conductor" => %{"run_id" => run_id, "status" => "running", "models" => @models}
      }
    }

    Fake.update(&put_in(&1.sessions[head], session))

    Fake.put_messages(head, [
      Fake.user("msg_start" <> Base.encode16(run_id, case: :lower), "Implement #1"),
      Fake.assistant("Half", %{"time" => %{"created" => 1}})
    ])

    Fake.update(&Map.put(&1, :prompt_fails, true))
    start_runner()
    sync()
    refute_received {:run_settled, _, _}

    Fake.update(&Map.put(&1, :prompt_fails, false))
    assert_receive {:run_settled, ^run_id, %{outcome: "completed"}}, 5_000
    # The refused prompt, then the retry.
    assert [%{"resume" => true}, %{"resume" => true}] =
             Fake.requests("POST", "/api/session/#{head}/prompt")
  end

  test "an abort settles the run only once its sessions are interrupted", %{run: run, head: head} do
    start_runner()
    run_id = run.id
    {:ok, _} = Runner.start_run(run_id, @cwd, "Implement #1 [fake:hang]", @models)
    sync()

    Fake.update(&Map.put(&1, :interrupt_fails, true))
    assert :ok = Runner.abort(run_id)
    refute_received {:run_settled, ^run_id, _}
    assert %{status: :running} = Runner.runs()[run_id]

    Fake.update(&Map.put(&1, :interrupt_fails, false))
    assert_receive {:run_settled, ^run_id, %{outcome: "failed", error: "aborted"}}, 5_000
    assert length(Fake.requests("POST", "/api/session/#{head}/interrupt")) >= 2
  end

  test "an abort waits for the subagents it could not list, and interrupts them too", %{
    run: run,
    head: head
  } do
    runner = start_runner()
    run_id = run.id
    {:ok, _} = Runner.start_run(run_id, @cwd, "Implement #1 [fake:hang]", @models)
    sync()

    # Started while the event stream was down, and the reconnect cannot list it.
    child = %{"id" => "ses_unlisted", "parentID" => head, "title" => "Subtask #2"}
    Fake.update(&put_in(&1.sessions["ses_unlisted"], child))
    Fake.put_messages("ses_unlisted", [Fake.user("msg_sub", "Implement #2")])
    Fake.update(&Map.put(&1, :list_fails, true))
    send(runner, :reconnect)
    sync()

    assert :ok = Runner.abort(run_id)
    refute_received {:run_settled, ^run_id, _}
    assert Fake.requests("POST", "/api/session/ses_unlisted/interrupt") == []

    Fake.update(&Map.put(&1, :list_fails, false))
    assert_receive {:run_settled, ^run_id, %{error: "aborted"}}, 5_000
    assert [_ | _] = Fake.requests("POST", "/api/session/ses_unlisted/interrupt")
  end

  test "asks the question of a subagent it found only when listing again", %{run: run, head: head} do
    runner = start_runner()
    run_id = run.id
    {:ok, _} = Runner.start_run(run_id, @cwd, "Implement #1 [fake:hang]", @models)
    sync()

    # Started while the event stream was down, already waiting on a form, and the reconnect cannot list it.
    child = %{"id" => "ses_asking", "parentID" => head, "title" => "Subtask #2"}

    form = %{
      "id" => "frm_child",
      "sessionID" => "ses_asking",
      "fields" => [%{"key" => "q0", "type" => "text", "title" => "Which database?"}]
    }

    Fake.update(&put_in(&1.sessions["ses_asking"], child))
    Fake.put_messages("ses_asking", [Fake.user("msg_sub", "Implement #2")])
    Fake.put_forms("ses_asking", [form])
    Fake.update(&Map.put(&1, :list_fails, true))
    send(runner, :reconnect)
    sync()
    assert Runs.list_questions(run_id) == []

    # Listed on the next try: its conversation and its question reach Phoenix.
    Fake.update(&Map.put(&1, :list_fails, false))
    eventually(fn -> assert [%{qid: "frm_child"}] = Runs.list_questions(run_id) end)
    assert "ses_asking" in Enum.map(Runs.conversations(run_id), &elem(&1, 0))
  end

  test "lists the sessions again after a restart when the listing fails", %{run: run, head: head} do
    run_id = run.id

    session = %{
      "id" => head,
      "location" => %{"directory" => @cwd},
      "metadata" => %{
        "conductor" => %{"run_id" => run_id, "status" => "running", "models" => @models}
      }
    }

    Fake.update(&put_in(&1.sessions[head], session))

    Fake.put_messages(head, [
      Fake.user("msg_start" <> Base.encode16(run_id, case: :lower), "Implement #1"),
      Fake.assistant("All done.\n\nDONE"),
      Fake.idle()
    ])

    Fake.update(&Map.put(&1, :list_fails, true))
    start_runner()
    sync()
    assert Runner.runs()[run_id] == nil

    Fake.update(&Map.put(&1, :list_fails, false))
    assert_receive {:run_settled, ^run_id, %{outcome: "completed"}}, 5_000
  end

  test "starting a run whose session finished before a restart decides it", %{
    run: run,
    head: head
  } do
    run_id = run.id

    session = %{
      "id" => head,
      "location" => %{"directory" => @cwd},
      "metadata" => %{
        "conductor" => %{"run_id" => run_id, "status" => "running", "models" => @models}
      }
    }

    Fake.update(&put_in(&1.sessions[head], session))

    Fake.put_messages(head, [
      Fake.user("msg_start" <> Base.encode16(run_id, case: :lower), "Implement #1"),
      Fake.assistant("All done.\n\nDONE"),
      Fake.idle()
    ])

    # A subagent of it still works.
    child = %{"id" => "ses_working", "parentID" => head, "title" => "Subtask #2"}
    Fake.update(&put_in(&1.sessions["ses_working"], child))
    Fake.put_messages("ses_working", [Fake.user("msg_sub", "Implement #2")])
    Fake.update(&%{&1 | active: MapSet.put(&1.active, "ses_working")})

    Fake.update(&Map.put(&1, :list_fails, true))
    runner = start_runner()
    sync()

    # The Coordinator starts the run again before the runner has listed the sessions: it is not decided while
    # its subagents cannot be listed, nor while the one found still works.
    assert {:ok, :running} = Runner.start_run(run_id, @cwd, "Implement #1", @models)
    sync()
    refute_received {:run_settled, ^run_id, _}

    Fake.update(&Map.put(&1, :list_fails, false))
    eventually(fn -> assert Runner.run_of_session("ses_working") == run_id end)
    refute_receive {:run_settled, ^run_id, _}, 300

    Fake.update(&%{&1 | active: MapSet.delete(&1.active, "ses_working")})
    send(runner, {:evaluate, run_id})
    assert_receive {:run_settled, ^run_id, %{outcome: "completed"}}, 5_000
  end

  test "writes the run to its session again when the write failed", %{run: run, head: head} do
    start_runner()
    run_id = run.id
    {:ok, _} = Runner.start_run(run_id, @cwd, "Implement #1 [fake:hang]", @models)
    sync()

    Fake.update(&Map.put(&1, :update_fails, true))
    assert :ok = Runner.abort(run_id)
    assert_receive {:run_settled, ^run_id, %{error: "aborted"}}
    assert get_in(Fake.get(& &1.sessions[head]), ["metadata", "conductor", "status"]) == "running"

    Fake.update(&Map.put(&1, :update_fails, false))

    eventually(fn ->
      assert %{"status" => "settled", "aborted" => true} =
               get_in(Fake.get(& &1.sessions[head]), ["metadata", "conductor"])
    end)
  end

  test "reads the transcript again when reading it failed at the end of the run", %{run: run} do
    start_runner()
    run_id = run.id
    {:ok, _} = Runner.start_run(run_id, @cwd, "Implement #1 [fake:hang]", @models)
    sync()
    final? = fn -> Enum.any?(Runs.list_events(run_id), &(inspect(&1.payload) =~ "All done.")) end

    # Reading the new messages fails; reading them all for the verdict does not.
    Fake.update(&Map.put(&1, :pages_fail, true))
    Fake.settle(run_id, "completed")
    assert_receive {:run_settled, ^run_id, %{outcome: "completed"}}, 5_000
    refute final?.()

    Fake.update(&Map.put(&1, :pages_fail, false))
    eventually(fn -> assert final?.() end)
  end

  test "recovers a run however many sessions the server has", %{run: run, head: head} do
    run_id = run.id

    others =
      for n <- 1..550, into: %{} do
        id = "ses_z" <> String.pad_leading("#{n}", 4, "0")
        {id, %{"id" => id, "location" => %{"directory" => @cwd}}}
      end

    session = %{
      "id" => head,
      "location" => %{"directory" => @cwd},
      "metadata" => %{
        "conductor" => %{"run_id" => run_id, "status" => "running", "models" => @models}
      }
    }

    Fake.update(&%{&1 | sessions: Map.put(Map.merge(&1.sessions, others), head, session)})

    Fake.put_messages(head, [
      Fake.user("msg_start" <> Base.encode16(run_id, case: :lower), "Implement #1")
    ])

    Fake.update(&%{&1 | active: MapSet.put(&1.active, head)})
    start_runner()
    sync()

    assert %{status: :running} = Runner.runs()[run_id]
  end

  test "drops a form gone with the old server after a restart, also when its forms could not be read at first",
       %{run: run, head: head} do
    run_id = run.id

    form = %{
      "id" => "frm_old",
      "fields" => [%{"key" => "q0", "type" => "text", "title" => "Which?"}]
    }

    question = %{"text" => "Which?", "form" => form, "session" => head, "answered" => false}

    session = %{
      "id" => head,
      "location" => %{"directory" => @cwd},
      "metadata" => %{
        "conductor" => %{
          "run_id" => run_id,
          "status" => "waiting_for_input",
          "models" => @models,
          "questions" => %{"frm_old" => question}
        }
      }
    }

    Fake.update(&put_in(&1.sessions[head], session))
    Runs.upsert_question(run_id, "frm_old", "Which?", form)

    Fake.put_messages(head, [
      Fake.user("msg_start" <> Base.encode16(run_id, case: :lower), "Implement #1"),
      Fake.assistant("All done.\n\nDONE"),
      Fake.idle()
    ])

    Fake.update(&Map.put(&1, :forms_fail, true))
    start_runner()
    sync()
    assert %{status: :waiting_for_input} = Runner.runs()[run_id]

    Fake.update(&Map.put(&1, :forms_fail, false))
    assert_receive {:run_settled, ^run_id, %{outcome: "completed"}}, 5_000
    assert Runs.list_questions(run_id) == []
  end

  test "fails a run when its execution fails, or the agent says so", %{run: run} do
    start_runner()
    run_id = run.id
    {:ok, _} = Runner.start_run(run_id, @cwd, "Implement #1 [fake:hang]", @models)
    Fake.settle(run_id, "failed", "The provider is down")
    assert_receive {:run_settled, ^run_id, %{outcome: "failed", error: "The provider is down"}}

    other = run_fixture(Runs.get_run!(run_id).project, "SHOP-2", %{status: :running})
    other_id = other.id
    {:ok, _} = Runner.start_run(other_id, @cwd, "Implement #2 [fake:fail]", @models)
    assert_receive {:run_settled, ^other_id, %{outcome: "failed", error: "could not do it"}}
  end

  test "waits for background subagents before deciding", %{run: run, head: head} do
    start_runner()
    run_id = run.id
    {:ok, _} = Runner.start_run(run_id, @cwd, "Implement #1 [fake:hang]", @models)

    Fake.put_messages("ses_child", [Fake.user("msg_sub", "Implement #2")])
    Fake.add_subagent(run_id, "ses_child", "Subtask #2")
    Fake.update(&%{&1 | active: MapSet.new(["ses_child"])})
    Fake.append(head, [Fake.assistant("Started the subagent."), Fake.idle()])
    Fake.emit(head, "session.execution.succeeded", %{"sessionID" => head})
    sync()
    refute_received {:run_settled, _, _}
    assert ["sub:Subtask #2"] = for({"ses_child", role} <- Runs.conversations(run_id), do: role)

    Fake.update(&%{&1 | active: MapSet.new()})
    Fake.append(head, [Fake.assistant("Subtask done.\n\nDONE"), Fake.idle()])
    Fake.emit(head, "session.execution.succeeded", %{"sessionID" => head})
    assert_receive {:run_settled, ^run_id, %{outcome: "completed"}}
  end

  test "an active grandchild keeps the run open after its parent finishes", %{
    run: run,
    head: head
  } do
    start_runner()
    run_id = run.id
    {:ok, _} = Runner.start_run(run_id, @cwd, "Implement #1 [fake:hang]", @models)
    Fake.add_subagent(run_id, "ses_child", "Subtask")
    Fake.add_child("ses_child", "ses_nested", "Verify changes")
    Fake.update(&%{&1 | active: MapSet.new(["ses_nested"])})
    Fake.emit("ses_nested", "session.execution.started", %{"sessionID" => "ses_nested"})
    Fake.finish("ses_child", "Finished my part.")
    Fake.finish(head, "DONE")

    assert Runner.run_of_session("ses_nested") == run_id
    assert Runner.runs()[run_id].status == :running
    refute_received {:run_settled, _, _}

    Fake.finish("ses_nested", "Verified.")
    # Allow the runner's grace period for the head to wake up after its last descendant finishes.
    assert_receive {:run_settled, ^run_id, %{outcome: "completed"}}, 8_000
  end

  test "opens a question for the agent's form and replies to it", %{run: run, head: head} do
    start_runner()
    run_id = run.id
    {:ok, _} = Runner.start_run(run_id, @cwd, "Implement #1 [fake:ask]", @models)
    sync()

    assert [
             %{
               qid: "frm_" <> _ = qid,
               form: %{"fields" => [_]},
               text: "Which database should I use?"
             }
           ] =
             Runs.list_questions(run_id)

    assert %{status: :waiting_for_input} = Runner.runs()[run_id]
    assert {:error, :form_reply_expected} = Runner.answer(run_id, qid, "Postgres")
    assert :ok = Runner.answer(run_id, qid, %{"q0" => "Postgres"})

    assert [%{"answer" => %{"q0" => "Postgres"}}] =
             Fake.requests("POST", "/api/session/#{head}/form/#{qid}/reply")

    assert_receive {:run_settled, ^run_id, %{outcome: "completed"}}
  end

  test "asks a human when the agent ends without a verdict, and prompts the answer", %{
    run: run,
    head: head
  } do
    start_runner()
    run_id = run.id
    {:ok, _} = Runner.start_run(run_id, @cwd, "Implement #1 [fake:hang]", @models)

    Fake.append(head, [Fake.assistant("Shall I also fix the docs?"), Fake.idle()])
    Fake.update(&%{&1 | active: MapSet.new()})
    Fake.emit(head, "session.execution.succeeded", %{"sessionID" => head})
    sync()

    assert [%{qid: "end:msg_a" <> _ = qid, form: nil, text: text}] = Runs.list_questions(run_id)
    assert text =~ "Shall I also fix the docs?"
    assert :ok = Runner.answer(run_id, qid, "Yes")
    assert [_, %{"text" => answer}] = Fake.requests("POST", "/api/session/#{head}/prompt")
    assert answer =~ "Answer: Yes"
    assert_receive {:run_settled, ^run_id, %{outcome: "completed"}}
  end

  test "steers a message into the working head", %{run: run, head: head} do
    start_runner()
    {:ok, _} = Runner.start_run(run.id, @cwd, "Implement #1 [fake:hang]", @models)
    assert {:ok, "msg_cdr" <> _ = id} = Runner.message(run.id, "Also update the README")

    assert [_, %{"id" => ^id, "delivery" => "steer"}] =
             Fake.requests("POST", "/api/session/#{head}/prompt")

    assert_receive {:agent_event, %{event: %{"live" => %{"inbox" => [%{"id" => ^id}]}}}}, 1_000
  end

  test "resumes a settled run with new instructions", %{run: run, head: head} do
    start_runner()
    run_id = run.id
    {:ok, _} = Runner.start_run(run_id, @cwd, "Implement #1", @models)
    assert_receive {:run_settled, ^run_id, _}

    assert {:error, "The agent had finished" <> _} = Runner.resume(run_id, "")
    assert {:ok, _} = Runner.resume(run_id, "Rename the function")
    assert_receive {:run_settled, ^run_id, %{outcome: "completed"}}

    assert [_, %{"text" => "Rename the function"}] =
             Fake.requests("POST", "/api/session/#{head}/prompt")
  end

  test "after a restart, resumes interrupted sessions and drops forms that went away", %{
    run: run,
    head: head
  } do
    start_runner()
    run_id = run.id
    {:ok, _} = Runner.start_run(run_id, @cwd, "Implement #1 [fake:ask]", @models)
    sync()
    assert [%{qid: qid}] = Runs.list_questions(run_id)
    stop_supervised!(Runner)

    # The server restarted: the form is gone and the session idles without an end marker.
    Fake.put_forms(head, [])
    Fake.update(&%{&1 | active: MapSet.new()})

    start_runner()
    sync()

    assert [%{"resume" => true, "text" => ""}] =
             Fake.requests("POST", "/api/session/#{head}/prompt") |> Enum.filter(& &1["resume"])

    assert %{questions: []} = Runner.runs()[run_id]
    assert_receive {:run_settled, ^run_id, %{outcome: "completed"}}
    refute Enum.any?(Runner.runs()[run_id].questions, &(&1.qid == qid))
  end

  test "after a restart, does not resume the sessions of a run being aborted", %{
    run: run,
    head: head
  } do
    start_runner()
    run_id = run.id
    {:ok, _} = Runner.start_run(run_id, @cwd, "Implement #1 [fake:hang]", @models)
    sync()

    Fake.update(&Map.put(&1, :interrupt_fails, true))
    assert :ok = Runner.abort(run_id)
    refute_received {:run_settled, _, _}
    stop_supervised!(Runner)

    # The server restarted: the session idles without an end marker, and interrupts go through again.
    Fake.update(&(&1 |> Map.put(:interrupt_fails, false) |> Map.put(:active, MapSet.new())))
    start_runner()
    sync()

    assert Fake.requests("POST", "/api/session/#{head}/prompt") |> Enum.filter(& &1["resume"]) ==
             []

    assert_receive {:run_settled, ^run_id, %{outcome: "failed", error: "aborted"}}
  end

  test "sessions an abort stopped stay stopped after the run goes on and Conductor restarts", %{
    run: run,
    head: head
  } do
    start_runner()
    run_id = run.id
    {:ok, _} = Runner.start_run(run_id, @cwd, "Implement #1 [fake:hang]", @models)
    Fake.add_subagent(run_id, "ses_child", "Subtask")

    Fake.put_messages("ses_child", [
      Fake.user("msg_sub", "Implement #2"),
      Fake.assistant("Working")
    ])

    Fake.update(&%{&1 | active: MapSet.put(&1.active, "ses_child")})
    sync()

    assert :ok = Runner.abort(run_id)
    assert_receive {:run_settled, ^run_id, %{error: "aborted"}}
    assert {:ok, _} = Runner.resume(run_id, "Go on with #1 [fake:hang]")
    stop_supervised!(Runner)

    # The server restarted: every session idles.
    Fake.update(&%{&1 | active: MapSet.new()})
    start_runner()
    sync()

    assert Fake.requests("POST", "/api/session/ses_child/prompt") |> Enum.filter(& &1["resume"]) ==
             []

    assert [%{"resume" => true}] =
             Fake.requests("POST", "/api/session/#{head}/prompt") |> Enum.filter(& &1["resume"])
  end

  test "a head interrupted by a restart goes on instead of failing, resumed once", %{
    run: run,
    head: head
  } do
    run_id = run.id

    session = %{
      "id" => head,
      "location" => %{"directory" => @cwd},
      "metadata" => %{
        "conductor" => %{"run_id" => run_id, "status" => "running", "models" => @models}
      }
    }

    Fake.update(&put_in(&1.sessions[head], session))

    Fake.put_messages(head, [
      Fake.user("msg_start" <> Base.encode16(run_id, case: :lower), "Implement #1"),
      Fake.assistant("Half"),
      Fake.idle("interrupted")
    ])

    # The run is started again before the runner has listed the sessions, and the resume is not under way yet when
    # the run is looked at again.
    Fake.update(&(&1 |> Map.put(:list_fails, true) |> Map.put(:prompt_fails, false)))
    start_runner()
    sync()
    assert {:ok, :running} = Runner.start_run(run_id, @cwd, "Implement #1", @models)
    send(Process.whereis(Runner), {:evaluate, run_id})
    sync()

    refute_received {:run_settled, ^run_id, %{outcome: "failed"}}
    resumes = Fake.requests("POST", "/api/session/#{head}/prompt") |> Enum.filter(& &1["resume"])
    assert [%{"id" => id} | _] = resumes
    assert Enum.all?(resumes, &(&1["id"] == id))
  end

  test "aborts every session of the run", %{run: run, head: head} do
    start_runner()
    run_id = run.id
    {:ok, _} = Runner.start_run(run_id, @cwd, "Implement #1 [fake:hang]", @models)
    Fake.add_subagent(run_id, "ses_child", "Subtask")
    sync()

    assert :ok = Runner.abort(run_id)
    assert_receive {:run_settled, ^run_id, %{outcome: "failed", error: "aborted"}}
    assert [_] = Fake.requests("POST", "/api/session/#{head}/interrupt")
    assert [_] = Fake.requests("POST", "/api/session/ses_child/interrupt")
  end

  test "lists chat models with their variants" do
    start_runner()

    assert {:ok,
            %{
              "chat" => [
                %{"providerID" => "faux", "id" => "faux-1", "variants" => ["low", "high"]},
                %{"id" => "faux-2"}
              ]
            }} = Runner.models_by_type()
  end

  test "lists the models once opencode has loaded its plugins, which add providers" do
    Fake.update(&%{&1 | plugin_misses: 3})
    start_runner()

    assert {:ok, %{"chat" => [%{"id" => "faux-1"}, %{"id" => "faux-2"}], "decision" => [_]}} =
             Runner.models_by_type()
  end

  test "lists the chat and the decision models with one request" do
    start_runner()

    assert {:ok,
            %{
              "chat" => [%{"id" => "faux-1"}, %{"id" => "faux-2"}],
              "decision" => [%{"id" => "decider-1"}]
            }} =
             Runner.models_by_type()

    assert [_] = Fake.requests("GET", "/api/model")
  end

  test "decides a run once a subagent that wakes nobody has ended", %{run: run} do
    start_runner()
    run_id = run.id
    {:ok, _} = Runner.start_run(run_id, @cwd, "Implement #1 [fake:hang]", @models)

    # A subagent the runner resumed after an opencode restart: the head's call that started it went with the
    # restart, so its end does not wake the head.
    Fake.add_subagent(run_id, "ses_child", "Subtask")
    Fake.update(&%{&1 | active: MapSet.put(&1.active, "ses_child")})
    Fake.emit("ses_child", "session.execution.started", %{"sessionID" => "ses_child"})
    Fake.settle(run_id, "completed")

    # Long enough for a re-check scheduled before to have come and gone: only the subagent's end is left.
    refute_receive {:run_settled, ^run_id, _}, 2_500

    Fake.finish("ses_child", "Subtask done.")
    assert_receive {:run_settled, ^run_id, %{outcome: "completed"}}, 8_000
  end

  test "does not decide a run while input waits for its head", %{run: run} do
    start_runner()
    run_id = run.id
    head = Fake.head(run_id)
    {:ok, _} = Runner.start_run(run_id, @cwd, "Implement #1 [fake:hang]", @models)

    Fake.update(&put_in(&1, [:inbox, head], [%{"id" => "msg_more", "sessionID" => head}]))
    Fake.settle(run_id, "completed")
    refute_receive {:run_settled, ^run_id, _}, 500

    # opencode took the input: its run ends as the agent says.
    Fake.update(&put_in(&1, [:inbox, head], []))
    assert_receive {:run_settled, ^run_id, %{outcome: "completed"}}, 5_000
  end

  test "reads every page when opencode hands out fewer messages a page than asked for" do
    Fake.update(&Map.put(&1, :page_cap, 2))
    messages = for n <- 1..5, do: Fake.user("msg_#{n}", "Message #{n}")
    Fake.put_messages("ses_paged", messages)

    assert {:ok, read} = Conductor.OpenCode.Client.messages("ses_paged")
    assert Enum.map(read, & &1["id"]) == Enum.map(messages, & &1["id"])
  end

  test "finds the run of a session" do
    start_runner()
    assert Runner.run_of_session("ses_unknown") == nil
    assert Runner.run_of_session(nil) == nil
  end

  test "splits a server-sent event stream" do
    assert {[%{"a" => 1}, %{"b" => 2}], "data: {\"c\""} =
             Runner.split_events("data: {\"a\":1}\n\nevent: x\ndata: {\"b\":2}\n\ndata: {\"c\"")
  end
end
