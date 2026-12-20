defmodule Conductor.OpenCode.Runner do
  @moduledoc """
  Runs Conductor's runs as opencode sessions, and reports what they do to `Conductor.Runs` and the Coordinator.

  A run is one head session (agent `conductor`, on the run's head model) and the child sessions its `subagent`
  calls create on the run's own subagents (see `Conductor.OpenCode.Server`). The session ids are the run's to choose
  (`ses_cdr<hex of run id>`), and so are the ids of the messages it sends, which makes starting a run and sending a
  prompt idempotent. What the runner must remember of a run (status, verdict, questions, models) is kept in the head
  session's metadata on the opencode server, so a restart finds it again.

  ## What it reports

  - Each conversation's feed through `Conductor.Runs.record_feed/4`: a `snapshot` once (all messages and the live
    state), then `update`s with the messages that are new or changed and the live state. The live state is
    `%{"busy" => bool, "streaming" => %{"message" => id, "text" => _, "reasoning" => _} | nil,
    "output" => %{call id => output of a running shell command}, "inbox" => [queued input]}`. Running tool calls,
    retries and compactions are in the messages themselves.
  - Questions through `Conductor.Runs.upsert_question/4`, and whether the run runs or waits through
    `Conductor.Runs.set_run_state/2`.
  - `{:run_settled, run_id, %{outcome: _, summary: _, error: _}}` to the Coordinator.

  ## Reading the server

  One event stream (`/api/event`) carries every session's events, whatever their location. Events only tell the
  runner when to look: it then reads a session's messages after the last one it read (opencode's message cursor),
  plus the ones still being written, by id, until they complete. The stream does not replay what it missed, so on
  reconnecting the runner reads every open run again.

  ## Lifecycle

  The head ends a turn also while its subagents work in the background (they wake it when they finish), so a run
  settles only when the head's execution ended and no session of the run is active. Its last answer then decides:
  `DONE` completes it, `FAILED: reason` fails it, and anything else becomes a question of the runner's own
  (`end:<message id>`), whose answer is a new prompt.

  Questions are opencode forms: the agent's `question` tool opens one and waits for the reply. When the server
  restarts, it marks running tool calls aborted and leaves sessions idle; the runner resumes them, drops forms
  that went with the old process (the agent asks again), and the Coordinator's `runs/0` sync withdraws those.
  """
  use GenServer
  require Logger

  alias Conductor.OpenCode.{Client, Error, Feed, Server}
  alias Conductor.Runs

  @live_interval 200
  @shell_interval 1_000
  @evaluate_retry 2_000
  # How long a head has to wake after a subagent ended before its run is evaluated.
  @wake_grace 5_000
  @output_max 16_000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Starts a run in `cwd` with `prompt`, on `models` (`%{\"head\" => ref, \"low\" => ref, ...}`). Idempotent."
  def start_run(run_id, cwd, prompt, models),
    do: call({:start_run, run_id, cwd, prompt, models})

  @doc "Answers a question: a form reply (`%{field key => value}`), or text for a question without a form."
  def answer(run_id, qid, answer), do: call({:answer, run_id, qid, answer})

  @doc "Tells the head agent something while it works; it reads it after its running tools. Returns the message id."
  def message(run_id, text), do: call({:message, run_id, text})

  @doc """
  Starts another turn of a settled run in its own sessions: with `text` as review feedback or instructions, or
  with `\"\"` to resume a run that failed where it stopped.
  """
  def resume(run_id, text), do: call({:resume, run_id, text, new_message_id()})

  @doc "Resumes the same head for a conflict, with a stable prompt ID for this run and commit."
  def resolve_conflict(run_id, sha, text),
    do: call({:resume, run_id, text, "msg_conflict" <> hex(run_id) <> sha})

  @doc "Delivers a single follow-up for all Codex findings on the reviewed commit."
  def fix_findings(run_id, sha, text),
    do: call({:resume, run_id, text, "msg_review" <> hex(run_id) <> sha})

  def abort(run_id), do: call({:abort, run_id})

  @doc """
  The runs the server has, for the Coordinator to reconcile with:
  `%{run_id => %{status: :running | :waiting_for_input | :settled, settled: map | nil, questions: [...]}}`, each
  question `%{qid, text, form, answered}`.
  """
  def runs, do: call(:runs)

  @doc """
  The models opencode can use, as `%{"chat" => models, "decision" => models}`, each model
  `%{"providerID", "id", "name", "variants" => [variant id]}`, by provider and name. Variants are a chat model's
  reasoning settings (`low`, `high`, ...), chosen per role in the settings. `defaultVariant` names the provider's
  default when available. Decision models have no variants and are only listed when requested by type.
  """
  def models_by_type, do: catalog(["chat", "decision"])

  # opencode loads its model catalog in the background after it starts, and providers that come from plugins (Claude
  # Agent's) only once its plugins have loaded (anomalyco/opencode#67008), which it shows by listing them: until it
  # does, or for 5 seconds, the models are not read yet. An empty list is retried for a few seconds too. Decision
  # models are asked for together with the chat models: on their own, opencode can answer none right after it starts.
  defp catalog(types) do
    await_plugins(25)
    catalog(types, 15)
  end

  defp await_plugins(tries) do
    case Client.plugins(Server.data_dir()) do
      {:ok, []} when tries > 1 ->
        Process.sleep(200)
        await_plugins(tries - 1)

      _ ->
        :ok
    end
  end

  defp catalog(types, tries) do
    case Client.models(Server.data_dir(), types) do
      {:ok, []} when tries > 1 ->
        Process.sleep(200)
        catalog(types, tries - 1)

      {:ok, models} ->
        {:ok, Map.new(types, &{&1, of_type(models, &1)})}

      error ->
        error
    end
  end

  defp of_type(models, type) do
    models
    |> Enum.filter(&((&1["type"] || "chat") == type and &1["enabled"] != false))
    |> Enum.map(fn model ->
      %{
        # A model reference names the catalog entry (`id`); `modelID` is what the provider's API calls it, which
        # entries such as a model's fast tier share.
        "providerID" => model["providerID"],
        "id" => model["id"],
        "name" => model["name"] || model["id"],
        "variants" => Enum.map(model["variants"] || [], & &1["id"]),
        "defaultVariant" => get_in(model, ["experimental", "defaultVariant"])
      }
    end)
    |> Enum.sort_by(&{&1["providerID"], &1["name"]})
  end

  @doc "The run a session (head or subagent) belongs to, or `nil`."
  def run_of_session(nil), do: nil

  def run_of_session(session) do
    case call({:run_of_session, session}) do
      {:error, _} -> nil
      run_id -> run_id
    end
  end

  defp call(message) do
    GenServer.call(__MODULE__, message, 60_000)
  catch
    :exit, {reason, _} -> {:error, {:runner_unavailable, reason}}
  end

  # ─── State ───────────────────────────────────────────────────────────────
  #
  # runs:     run_id => %{head, cwd, models, status, settled, aborted, questions: %{qid => question}, sessions,
  #           stopped: the sessions an abort interrupted, which stay so until told to go on}
  # sessions: session id => %{run_id, role, listed: whether its subagents are known, sent: %{open message id => hash},
  #           cursor, open, attached, live, shells}
  #           (`cursor`: opencode's cursor after the last message read; `open`: ids of messages that may still change)
  # stream:   pid of the event stream, every session's events

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    state = %{
      runs: %{},
      sessions: %{},
      stream: nil,
      timers: %{},
      forward_to: Keyword.get(opts, :forward_to)
    }

    {:ok, state, {:continue, :recover}}
  end

  @impl true
  def handle_continue(:recover, state) do
    state = ensure_stream(state)

    try do
      {:noreply, recover(state)}
    rescue
      error ->
        Logger.error(
          "opencode runner recovery: #{Exception.format(:error, error, __STACKTRACE__)}"
        )

        {:noreply, schedule(state, :recover, :recover, @evaluate_retry)}
    end
  end

  @impl true
  def handle_call(request, _from, state) do
    {reply, state} = request(request, state)
    {:reply, reply, state}
  rescue
    error ->
      Logger.error(
        "opencode runner #{inspect(request, limit: 3)}: #{Exception.format(:error, error, __STACKTRACE__)}"
      )

      {:reply, {:error, Exception.message(error)}, state}
  end

  # ─── Requests ────────────────────────────────────────────────────────────

  defp request({:run_of_session, session}, state),
    do: {get_in(state.sessions, [session, :run_id]), state}

  defp request(:runs, state) do
    runs =
      Map.new(state.runs, fn {run_id, run} ->
        questions =
          for {qid, q} <- run.questions,
              do: %{qid: qid, text: q["text"], form: q["form"], answered: q["answered"]}

        {run_id, %{status: run.status, settled: run.settled, questions: questions}}
      end)

    {runs, state}
  end

  defp request({:start_run, run_id, cwd, prompt, models}, state) do
    case state.runs[run_id] do
      %{} = run -> {{:ok, run.status}, state}
      nil -> start_run(run_id, cwd, prompt, models, state)
    end
  end

  defp request({:answer, run_id, qid, answer}, state) do
    with {:ok, run} <- open_run(state, run_id),
         %{} = question <- run.questions[qid] || {:error, :unknown_question},
         true <- !question["answered"] || {:error, :already_answered},
         :ok <- deliver_answer(run, qid, question, answer) do
      run = put_in(run.questions[qid]["answered"], true)
      open? = Enum.any?(run.questions, fn {_, q} -> !q["answered"] end)
      run = if open?, do: run, else: %{run | status: :running}
      state = save(state, run_id, run)
      if run.status == :running, do: Runs.set_run_state(run_id, :running)
      {:ok, state}
    else
      {:error, _} = error -> {error, state}
    end
  end

  defp request({:message, run_id, text}, state) do
    id = new_message_id()

    with {:ok, run} <- open_run(state, run_id),
         true <- run.status == :running || {:error, :not_running},
         {:ok, _} <- Client.prompt(run.head, %{id: id, text: text, delivery: "steer"}) do
      {{:ok, id}, state}
    else
      {:error, _} = error -> {error, state}
    end
  end

  defp request({:resume, run_id, text, id}, state) do
    text = String.trim(text || "")

    with %{} = run <- state.runs[run_id] || {:error, :unknown_run},
         true <- run.status == :settled || {:error, :not_settled},
         {:ok, prompt} <- resume_prompt(run, id, text),
         :ok <- Server.put_run(run_id, run.models, run.cwd),
         {:ok, _} <- prompt_or_drop(run_id, run.head, prompt) do
      run = %{
        run
        | status: :running,
          settled: nil,
          aborted: false,
          stopped: List.delete(run.stopped, run.head),
          questions: withdraw_open_questions(run_id, run.questions)
      }

      state = save(state, run_id, run)
      Runs.set_run_state(run_id, :running)
      {{:ok, id}, state}
    else
      {:error, _} = error -> {error, state}
    end
  end

  defp request({:abort, run_id}, state) do
    case state.runs[run_id] do
      nil ->
        {{:error, :unknown_run}, state}

      %{status: :settled} ->
        {:ok, state}

      run ->
        state = save(state, run_id, %{run | aborted: true})
        # Through evaluate, which first makes sure it knows every session to interrupt.
        {:ok, evaluate(state, run_id)}
    end
  end

  defp open_run(state, run_id) do
    case state.runs[run_id] do
      nil -> {:error, :unknown_run}
      %{status: :settled} -> {:error, :settled}
      run -> {:ok, run}
    end
  end

  defp start_run(run_id, cwd, prompt, models, state) do
    head = session_id(run_id)

    run = %{
      head: head,
      cwd: cwd,
      models: models,
      status: :running,
      settled: nil,
      aborted: false,
      stopped: [],
      questions: %{},
      sessions: [head]
    }

    attrs = %{
      id: head,
      location: %{directory: cwd},
      agent: "conductor",
      model: models["head"],
      metadata: %{"conductor" => metadata(run_id, run)}
    }

    # The subagents are declared before a prompt that may give them work.

    with :ok <- Server.put_run(run_id, models, cwd),
         {:ok, _} <- Client.create_session(attrs),
         {:ok, _} <- Client.prompt(head, %{id: "msg_start" <> hex(run_id), text: prompt}) do
      state = state |> put_run(run_id, run) |> track_session(head, run_id, "head")
      Runs.set_run_state(run_id, :running)

      # The session may be one a start before a restart made, which finished meanwhile: nothing else would decide it.
      # Its subagents may still work: it is tracked as not listed yet, so evaluate lists them first.
      {{:ok, :running}, state |> refresh(head) |> evaluate(run_id)}
    else
      {:error, _} = error ->
        # The run's subagents were declared for it; a run that does not start has no use for them.
        Server.drop_run(run_id)
        {error, state}
    end
  end

  # Sends the prompt that resumes a settled run whose subagents were just declared again, and takes them away again
  # when it is not sent: the run does not go on.
  defp prompt_or_drop(run_id, session, prompt) do
    with {:error, _} = error <- Client.prompt(session, prompt) do
      Server.drop_run(run_id)
      error
    end
  end

  # An empty resume goes on from where a failed run stopped; a run the agent ended needs to be told what next.
  defp resume_prompt(run, id, "") do
    with {:ok, messages} <- Client.messages(run.head) do
      case Feed.outcome(messages) do
        :succeeded -> {:error, "The agent had finished; tell it how to go on."}
        _ -> {:ok, %{id: id, text: "", resume: true}}
      end
    end
  end

  defp resume_prompt(_run, id, text), do: {:ok, %{id: id, text: text}}

  # Questions left open when the run ended (it was aborted while it waited) are not asked any more: the message that
  # goes on is the answer now, and an open one would keep the run from settling.
  defp withdraw_open_questions(run_id, questions) do
    {open, answered} = Map.split_with(questions, fn {_, q} -> !q["answered"] end)

    Runs.withdraw_questions(run_id, Map.keys(open))
    answered
  end

  # A form is answered where it waits. One that went away meanwhile reaches the agent as a message instead; when
  # the server cannot say, the answer fails and can be sent again.
  defp deliver_answer(
         run,
         qid,
         %{"form" => %{"id" => form}, "session" => session} = question,
         reply
       )
       when is_map(reply) do
    with {:ok, forms} <- Client.forms(session) do
      if Enum.any?(forms, &(&1["id"] == form)) do
        with {:ok, _} <- Client.reply_form(session, form, reply), do: :ok
      else
        answer_by_message(
          session || run.head,
          qid,
          question,
          Feed.reply_text(question["form"], reply)
        )
      end
    end
  end

  defp deliver_answer(_run, _qid, %{"form" => %{}}, _text), do: {:error, :form_reply_expected}

  defp deliver_answer(run, qid, question, text) when is_binary(text),
    do: answer_by_message(question["session"] || run.head, qid, question, text)

  defp deliver_answer(_run, _qid, _question, _answer), do: {:error, :text_answer_expected}

  defp answer_by_message(session, qid, question, text) do
    content =
      "A human answered your question.\n\nQuestion: #{question["text"]}\n\nAnswer: #{text}"

    case Client.prompt(session, %{id: "msg_answer" <> hex(qid), text: content}) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  # ─── Events ──────────────────────────────────────────────────────────────

  @impl true
  def handle_info({:opencode_event, event}, state) do
    {:noreply, handle_event(event, state)}
  rescue
    error ->
      Logger.error(
        "opencode event #{event["type"]}: #{Exception.format(:error, error, __STACKTRACE__)}"
      )

      {:noreply, state}
  end

  # The event stream ended (the server restarted, or the connection dropped): reconnect and catch up from the API,
  # since the stream does not replay what was missed.
  def handle_info({:EXIT, pid, reason}, %{stream: pid} = state) do
    Logger.warning("opencode event stream ended: #{inspect(reason)}")
    Process.send_after(self(), :reconnect, 1_000)
    {:noreply, %{state | stream: nil}}
  end

  # Timers and the stream's own messages. What they do reads the server, the database and what they return: a
  # surprise in there is logged, and the runner keeps its runs (a crash would take the Coordinator down with it).
  # The state from before the timer fired still holds its key, which would keep that timer from ever being set
  # again: the key goes, and the timer is tried again later.
  def handle_info(message, state) do
    info(message, state)
  rescue
    error ->
      Logger.error(
        "opencode runner #{inspect(message, limit: 3)}: #{Exception.format(:error, error, __STACKTRACE__)}"
      )

      case timer_key(message) do
        nil ->
          {:noreply, state}

        key ->
          state = %{state | timers: Map.delete(state.timers, key)}
          {:noreply, schedule(state, key, message, @evaluate_retry)}
      end
  end

  # The key in `timers` of each timer message.
  defp timer_key({:flush_live, sid}), do: {:live, sid}
  defp timer_key({:collect_forms, sid}), do: {:forms, sid}
  defp timer_key({:resume_interrupted, run_id}), do: {:resume, run_id}
  defp timer_key({:save, run_id}), do: {:save, run_id}
  defp timer_key({:refresh, sid}), do: {:refresh, sid}
  defp timer_key(:recover), do: :recover
  defp timer_key({:drop_gone_forms, run_id}), do: {:gone_forms, run_id}
  defp timer_key({:evaluate, run_id}), do: {:evaluate, run_id}
  defp timer_key({:poll_shells, sid}), do: {:shells, sid}
  defp timer_key(_message), do: nil

  defp info({:flush_live, session}, state) do
    state = %{state | timers: Map.delete(state.timers, {:live, session})}

    case state.sessions[session] do
      %{attached: true} = s -> feed(s, session, %{"type" => "update", "live" => s.live})
      _ -> :ok
    end

    {:noreply, state}
  end

  defp info({:collect_forms, sid}, state) do
    state = %{state | timers: Map.delete(state.timers, {:forms, sid})}
    {:noreply, collect_forms(state, sid)}
  end

  defp info({:resume_interrupted, run_id}, state) do
    state = %{state | timers: Map.delete(state.timers, {:resume, run_id})}

    case state.runs[run_id] do
      %{status: status} when status != :settled -> {:noreply, resume_interrupted(state, run_id)}
      _ -> {:noreply, state}
    end
  end

  defp info({:save, run_id}, state) do
    state = %{state | timers: Map.delete(state.timers, {:save, run_id})}
    {:noreply, if(state.runs[run_id], do: write_metadata(state, run_id), else: state)}
  end

  defp info({:refresh, sid}, state) do
    state = %{state | timers: Map.delete(state.timers, {:refresh, sid})}
    {:noreply, refresh(state, sid)}
  end

  defp info(:recover, state) do
    state = %{state | timers: Map.delete(state.timers, :recover)}
    {:noreply, recover(state)}
  end

  defp info({:drop_gone_forms, run_id}, state) do
    state = %{state | timers: Map.delete(state.timers, {:gone_forms, run_id})}

    case state.runs[run_id] do
      %{status: status} when status != :settled ->
        {:noreply, state |> drop_gone_forms(run_id) |> evaluate(run_id)}

      _ ->
        {:noreply, state}
    end
  end

  defp info({:evaluate, run_id}, state) do
    state = %{state | timers: Map.delete(state.timers, {:evaluate, run_id})}
    {:noreply, evaluate(state, run_id)}
  end

  defp info({:poll_shells, session}, state) do
    state = %{state | timers: Map.delete(state.timers, {:shells, session})}
    {:noreply, poll_shells(state, session)}
  end

  defp info(:reconnect, state), do: {:noreply, state |> ensure_stream() |> catch_up()}

  # The stream is connected only some time after it is started: what happened until then is read again now.
  defp info({:stream_connected, pid}, %{stream: pid} = state),
    do: {:noreply, catch_up(state)}

  defp info(_message, state), do: {:noreply, state}

  # Reads every open run again, for the events the stream did not carry: subagents may have started meanwhile, so
  # every session of an open run is listed again.
  defp catch_up(state) do
    state =
      for {_run_id, %{status: status} = run} <- state.runs,
          status != :settled,
          sid <- run.sessions,
          reduce: state,
          do: (state -> update_session(state, sid, &%{&1 | listed: false}))

    state = adopt_children(state)

    Enum.reduce(state.runs, state, fn
      {_run_id, %{status: :settled}}, state ->
        state

      {run_id, run}, state ->
        run.sessions
        |> Enum.reduce(state, &(&2 |> refresh(&1) |> collect_forms(&1)))
        |> evaluate(run_id)
    end)
  end

  defp handle_event(%{"type" => "session.created", "data" => data}, state) do
    with parent when is_binary(parent) <- data["parentID"],
         %{run_id: run_id} <- state.sessions[parent],
         sid = data["sessionID"],
         nil <- state.sessions[sid] do
      # Its own subagents will come as events too.
      state
      |> add_child(run_id, Map.put(data, "id", sid), true)
      |> refresh(sid)
    else
      _ -> state
    end
  end

  defp handle_event(%{"type" => "session." <> kind = type, "data" => data}, state)
       when type in ~w(session.text.delta session.reasoning.delta) do
    part = String.trim_trailing(kind, ".delta")
    live(state, data["sessionID"], &stream(&1, data["assistantMessageID"], part, data["delta"]))
  end

  # A call shows as running in its message; a shell command's output comes from the shell while it runs.
  defp handle_event(%{"type" => "session.tool.called", "data" => data}, state),
    do: refresh(state, data["sessionID"])

  defp handle_event(%{"type" => "session.tool.progress", "data" => data}, state) do
    case get_in(data, ["metadata", "shellID"]) do
      shell when is_binary(shell) -> watch_shell(state, data["sessionID"], data["id"], shell)
      _ -> state
    end
  end

  defp handle_event(%{"type" => type, "data" => data}, state)
       when type in ~w(session.tool.success session.tool.failed) do
    sid = data["sessionID"]

    state
    |> update_session(sid, &%{&1 | shells: Map.delete(&1.shells, data["id"])})
    |> live(sid, &%{&1 | "output" => Map.delete(&1["output"], data["id"])})
    |> refresh(sid)
  end

  # A session that works again (the head gave a stopped subagent new work) is no longer kept stopped.
  defp handle_event(%{"type" => "session.execution.started", "data" => data}, state) do
    sid = data["sessionID"]

    state =
      with %{run_id: run_id} <- state.sessions[sid],
           %{stopped: stopped} = run when stopped != [] <- state.runs[run_id],
           true <- sid in stopped and run.status != :settled do
        save(state, run_id, %{run | stopped: List.delete(stopped, sid)})
      else
        _ -> state
      end

    live(state, sid, &%{&1 | "busy" => true})
  end

  defp handle_event(%{"type" => type, "data" => data}, state)
       when type in ~w(session.step.ended session.step.failed session.retry.scheduled
                       session.compaction.started session.compaction.ended session.compaction.failed) do
    state
    |> live(data["sessionID"], &%{&1 | "streaming" => nil})
    |> refresh(data["sessionID"])
  end

  defp handle_event(%{"type" => type, "data" => data}, state)
       when type in ~w(session.execution.succeeded session.execution.failed session.execution.interrupted) do
    sid = data["sessionID"]

    # Its shells are over too, also one whose call ended without an event of its own.
    state =
      state
      |> update_session(sid, &%{&1 | shells: %{}})
      |> live(sid, &%{&1 | "busy" => false, "streaming" => nil, "output" => %{}})
      |> refresh(sid)

    # A subagent's end wakes the head, which then ends again. A subagent the runner resumed after an opencode
    # restart wakes nobody: its run is evaluated once the head had time to wake, as nothing else would.
    case state.sessions[sid] do
      %{role: "head", run_id: run_id} -> evaluate(state, run_id)
      %{run_id: run_id} -> schedule(state, {:evaluate, run_id}, {:evaluate, run_id}, @wake_grace)
      _ -> state
    end
  end

  defp handle_event(%{"type" => type, "data" => data}, state)
       when type in ~w(session.inbox.enqueued session.inbox.delivered session.inbox.cancelled) do
    sid = data["sessionID"]

    inbox =
      case Client.inbox(sid) do
        {:ok, items} -> items
        _ -> []
      end

    state |> live(sid, &%{&1 | "inbox" => inbox}) |> refresh(sid)
  end

  defp handle_event(%{"type" => "form.created", "data" => data}, state) do
    case data["sessionID"] || get_in(data, ["form", "sessionID"]) do
      nil -> state
      sid -> collect_forms(state, sid)
    end
  end

  defp handle_event(_event, state), do: state

  # Opens a question for every form of the session the run does not know yet.
  defp collect_forms(state, sid) do
    with %{run_id: run_id} <- state.sessions[sid],
         {:ok, forms} <- Client.forms(sid) do
      Enum.reduce(forms, state, fn form, state ->
        run = state.runs[run_id]
        qid = form["id"]

        if run.status == :settled,
          do: state,
          else: open_question(state, run_id, qid, Feed.form_text(form), sid, form)
      end)
    else
      # The form event may have been the only sign of the question: look again later.
      {:error, reason} ->
        Logger.warning("opencode runner: cannot read the forms of #{sid}: #{inspect(reason)}")
        schedule(state, {:forms, sid}, {:collect_forms, sid}, @evaluate_retry)

      _ ->
        state
    end
  end

  # ─── Run lifecycle ───────────────────────────────────────────────────────

  defp evaluate(state, run_id) do
    run = state.runs[run_id]

    cond do
      run == nil or run.status == :settled ->
        state

      true ->
        state = list_again(state, run_id, run)

        if unlisted(state, state.runs[run_id]) != [] do
          state
          |> resume_interrupted_head(run_id)
          |> schedule({:evaluate, run_id}, {:evaluate, run_id}, @evaluate_retry)
        else
          evaluate_known(state, run_id)
        end
    end
  end

  # A run whose sessions are all known is decided, or settled once aborted. Until the subagents of each are listed,
  # a subagent started while the stream was down may still work: deciding could settle the run under it, and an
  # abort would not interrupt it.
  # Subagents found this way are read like those catch-up finds: their messages, and the questions they wait on.
  defp list_again(state, run_id, run) do
    state = adopt_children(state, unlisted(state, run))

    (state.runs[run_id].sessions -- run.sessions)
    |> Enum.reduce(state, &(&2 |> refresh(&1) |> collect_forms(&1)))
  end

  # A head an opencode restart interrupted goes on meanwhile: resuming settles nothing, and a resume of the same stop
  # sent again is the same message.
  defp resume_interrupted_head(state, run_id) do
    run = state.runs[run_id]

    with false <- run.aborted or run.head in run.stopped,
         {:ok, messages} <- Client.messages(run.head),
         :interrupted <- Feed.outcome(messages) do
      resume_session(run_id, run.head, messages)
    end

    state
  end

  defp evaluate_known(state, run_id) do
    run = state.runs[run_id]

    cond do
      run.aborted -> finish_abort(state, run_id)
      Enum.any?(run.questions, fn {_, q} -> !q["answered"] end) -> state
      true -> decide_when_idle(state, run_id, run)
    end
  end

  # An aborted run settles once every session of it is interrupted: until then an agent may still change the
  # workspace, which a retry would share. A failed interrupt is tried again later.
  defp finish_abort(state, run_id) do
    failures =
      for session <- state.runs[run_id].sessions,
          {:error, reason} <- [Client.interrupt(session)],
          do: {session, reason}

    if failures == [] do
      run = state.runs[run_id]

      state
      |> put_run(run_id, %{run | stopped: Enum.uniq(run.stopped ++ run.sessions)})
      |> settle(run_id, failed("aborted"))
    else
      Logger.warning("opencode runner: cannot interrupt #{run_id} yet: #{inspect(failures)}")
      schedule(state, {:evaluate, run_id}, {:evaluate, run_id}, @evaluate_retry)
    end
  end

  # Decides only when no session of the run is active. When the server cannot say, it asks again later: a subagent
  # may still be working, and deciding now could settle the run or turn an interim answer into a question.
  # A session still listed after its execution ended is one the server has not caught up on: no later end event
  # would ask again, so it asks again itself. One still working asks again when it ends (a subagent too).
  # Input still queued for the head (a message sent meanwhile) is run next: the run is not decided before.
  defp decide_when_idle(state, run_id, run) do
    case Client.active_sessions() do
      {:ok, active} when is_map(active) ->
        listed = Enum.filter(run.sessions, &Map.has_key?(active, &1))

        cond do
          listed == [] ->
            case Client.inbox(run.head) do
              {:ok, []} ->
                decide(state, run_id)

              # opencode starts the input, and the head's end evaluates the run again; until it starts, it is
              # asked again.
              {:ok, _queued} ->
                schedule(state, {:evaluate, run_id}, {:evaluate, run_id}, @evaluate_retry)

              {:error, reason} ->
                Logger.warning(
                  "opencode runner: cannot read the inbox of #{run_id}: #{inspect(reason)}"
                )

                schedule(state, {:evaluate, run_id}, {:evaluate, run_id}, @evaluate_retry)
            end

          Enum.all?(listed, &match?(%{live: %{"busy" => false}}, state.sessions[&1])) ->
            schedule(state, {:evaluate, run_id}, {:evaluate, run_id}, @evaluate_retry)

          true ->
            state
        end

      other ->
        Logger.warning(
          "opencode runner: cannot tell whether #{run_id} is idle: #{inspect(other)}"
        )

        schedule(state, {:evaluate, run_id}, {:evaluate, run_id}, @evaluate_retry)
    end
  end

  defp decide(state, run_id) do
    run = state.runs[run_id]

    case Client.messages(run.head) do
      {:ok, messages} ->
        case Feed.outcome(messages) do
          # No session is active, yet the head has not ended since it was last told something: the server lists
          # the `idle` marker after it reports the end, or a prompt has not started yet. The end event may have
          # come already, so nothing else would decide the run: ask again later.
          :unknown ->
            schedule(state, {:evaluate, run_id}, {:evaluate, run_id}, @evaluate_retry)

          {:failed, reason} ->
            settle(state, run_id, failed(reason))

          # Only an abort interrupts on purpose, and it settles the run itself: a head interrupted otherwise (an
          # opencode restart) goes on, also when a resume sent just before is not under way yet.
          :interrupted ->
            if run.head in run.stopped do
              settle(state, run_id, failed("interrupted"))
            else
              case resume_session(run_id, run.head, messages) do
                :ok ->
                  state

                {:error, _} ->
                  schedule(state, {:evaluate, run_id}, {:evaluate, run_id}, @evaluate_retry)
              end
            end

          :succeeded ->
            text = Feed.last_answer(messages) || ""

            case Feed.parse_verdict(text) do
              %{outcome: outcome, error: error} ->
                settle(state, run_id, %{outcome: outcome, error: error, summary: text})

              nil ->
                end_question(state, run_id, Feed.last_answer_id(messages), text)
            end
        end

      # The head's last event may have come already, so nothing else would decide the run: ask again later.
      {:error, reason} ->
        Logger.warning("opencode runner: cannot read #{run_id}: #{inspect(reason)}")
        schedule(state, {:evaluate, run_id}, {:evaluate, run_id}, @evaluate_retry)
    end
  end

  defp end_question(state, run_id, message_id, text) do
    qid = "end:" <> (message_id || "none")
    question = "The agent stopped without DONE or FAILED. Its last message:\n\n#{text}"
    open_question(state, run_id, qid, question, state.runs[run_id].head)
  end

  # A question the run waits on: an opencode form a session asked, or Conductor's own (no form). One already asked
  # is left as it is.
  defp open_question(state, run_id, qid, text, session, form \\ nil) do
    run = state.runs[run_id]

    if Map.has_key?(run.questions, qid) do
      state
    else
      question =
        %{"text" => text, "answered" => false, "session" => session}
        |> then(&if(form, do: Map.put(&1, "form", form), else: &1))

      run = %{run | status: :waiting_for_input, questions: Map.put(run.questions, qid, question)}
      state = save(state, run_id, run)
      Runs.upsert_question(run_id, qid, text, form)
      Runs.set_run_state(run_id, :waiting_for_input)
      state
    end
  end

  defp settle(state, run_id, settled) do
    run = %{state.runs[run_id] | status: :settled, settled: settled}
    state = save(state, run_id, run)
    Server.drop_run(run_id)
    notify(state, {:run_settled, run_id, settled})
    state
  end

  defp failed(reason), do: %{outcome: "failed", summary: "", error: reason}

  defp notify(state, message) do
    case state.forward_to || Process.whereis(Conductor.Coordinator) do
      nil -> :ok
      dest -> send(dest, message)
    end
  end

  # ─── Recovery ────────────────────────────────────────────────────────────

  # Finds the runs on the server again. A session the server was running when it stopped does nothing until told
  # to resume, so every interrupted session of an open run is resumed; forms that went with the old process are
  # dropped (the agent asks again).
  defp recover(state) do
    case Client.sessions() do
      {:ok, sessions} ->
        heads =
          for s <- sessions,
              is_nil(s["parentID"]),
              get_in(s, ["metadata", "conductor"]),
              started?(s),
              do: s

        children = Enum.group_by(sessions, & &1["parentID"])

        # A run the Coordinator started again while the listing failed is known already; its subagents are not.
        heads
        |> Enum.reject(&Map.has_key?(state.runs, &1["metadata"]["conductor"]["run_id"]))
        |> Enum.reduce(
          state,
          &recover_head(&2, &1, children)
        )
        |> then(fn state ->
          # The subagents of every open run are declared, and waited for, at once: one by one, many runs would
          # keep the runner from answering for longer than its callers wait.
          open =
            for {run_id, %{status: s} = run} <- state.runs,
                s != :settled,
                do: {run_id, run.models, run.cwd}

          Server.put_runs(open)

          Enum.reduce(state.runs, state, fn {run_id, run}, state ->
            recover_run(state, run_id, run)
          end)
        end)

      {:error, reason} ->
        Logger.error("opencode runner could not list sessions: #{inspect(reason)}")
        schedule(state, :recover, :recover, @evaluate_retry)
    end
  end

  # A running run's head without the start message is a start that stopped between creating the session and sending
  # the prompt. It is left out: the Coordinator starts a run the runner does not know again, and `start_run` picks
  # up the session and sends the prompt with the same id. So is one whose messages cannot be read: sent again, the
  # prompt is the same message, and the session goes on as it was.
  defp started?(%{"id" => head, "metadata" => %{"conductor" => meta}}) do
    with "running" <- meta["status"] || "running",
         {:ok, messages} <- Client.messages(head) do
      start = "msg_start" <> hex(meta["run_id"])
      Enum.any?(messages, &(&1["id"] == start))
    else
      {:error, reason} ->
        Logger.warning(
          "opencode runner: cannot read #{head}, left to start again: #{inspect(reason)}"
        )

        false

      _ ->
        true
    end
  end

  defp recover_head(state, session, children) do
    meta = session["metadata"]["conductor"]
    run_id = meta["run_id"]

    run = %{
      head: session["id"],
      cwd: get_in(session, ["location", "directory"]),
      models: meta["models"] || %{},
      status: status_atom(meta["status"]),
      settled: atomize_settled(meta["settled"]),
      aborted: meta["aborted"] || false,
      stopped: meta["stopped"] || [],
      questions: meta["questions"] || %{},
      sessions: [session["id"]]
    }

    # The listing has every subagent of an open run, theirs too: each session is listed with it. A settled run's
    # are not tracked: should it go on, they are listed before it is decided.
    if run.status == :settled do
      state |> put_run(run_id, run) |> track_session(run.head, run_id, "head", false)
    else
      state = state |> put_run(run_id, run) |> track_session(run.head, run_id, "head", true)
      Enum.reduce(descendants(children, run.head), state, &add_child(&2, run_id, &1, true))
    end
  end

  # The sessions started from `parent` (`children`: sessions by parent id), and from those in turn, each before
  # its own, oldest first.
  defp descendants(children, parent) do
    children
    |> Map.get(parent, [])
    |> Enum.sort_by(&get_in(&1, ["time", "created"]))
    |> Enum.flat_map(&[&1 | descendants(children, &1["id"])])
  end

  # A subagent session of a run, named by its title (or agent) as the subagent tool names it, so its role is the
  # same however the runner learns of it. `listed` says whether its own subagents are known.
  defp add_child(state, run_id, %{"id" => sid} = session, listed) do
    run = state.runs[run_id]
    role = "sub:" <> (session["title"] || session["agent"] || sid)

    state
    |> put_run(run_id, %{run | sessions: run.sessions ++ [sid]})
    |> track_session(sid, run_id, role, listed)
  end

  # The sessions of a run whose subagents are not known: the run may have more sessions than it tracks.
  defp unlisted(state, run), do: Enum.reject(run.sessions, &state.sessions[&1].listed)

  # Lists the subagents of the open runs' sessions not listed yet, and theirs in turn: the sessions the runner
  # missed the `session.created` event of. Settled runs are not asked about.
  defp adopt_children(state) do
    parents =
      for {_run_id, %{status: status} = run} <- state.runs,
          status != :settled,
          sid <- unlisted(state, run),
          do: sid

    adopt_children(state, parents)
  end

  defp adopt_children(state, []), do: state

  defp adopt_children(state, [parent | rest]) do
    case Client.child_sessions(parent) do
      {:ok, children} ->
        %{run_id: run_id} = state.sessions[parent]
        new = Enum.reject(children, &Map.has_key?(state.sessions, &1["id"]))

        state =
          new
          |> Enum.reduce(state, &add_child(&2, run_id, &1, false))
          |> update_session(parent, &%{&1 | listed: true})

        adopt_children(state, rest ++ Enum.map(new, & &1["id"]))

      {:error, reason} ->
        Logger.warning(
          "opencode runner could not list the subagents of #{parent}: #{inspect(reason)}"
        )

        adopt_children(state, rest)
    end
  end

  defp recover_run(state, _run_id, %{status: :settled}), do: state

  defp recover_run(state, run_id, run) do
    state = Enum.reduce(run.sessions, state, &refresh(&2, &1))
    state = drop_gone_forms(state, run_id)
    state = resume_interrupted(state, run_id)
    state = Enum.reduce(run.sessions, state, &collect_forms(&2, &1))
    evaluate(state, run_id)
  end

  # Resumes the sessions of the run that the server left interrupted. Nothing else would wake them, so when the
  # server cannot say or does not take the prompt, it tries again later; a resumed session is active, or no longer
  # interrupted, the next time. An aborted run is not resumed: its sessions are to stay interrupted.
  defp resume_interrupted(state, run_id) do
    case state.runs[run_id] do
      %{aborted: true} -> state
      run -> resume_sessions(state, run_id, run)
    end
  end

  defp resume_sessions(state, run_id, run) do
    failures =
      case Client.active_sessions() do
        {:ok, active} when is_map(active) ->
          for session <- run.sessions,
              not Map.has_key?(active, session),
              session not in run.stopped,
              {:error, reason} <- [resume_if_interrupted(run_id, session)],
              do: reason

        other ->
          [other]
      end

    if failures == [] or run.status == :settled do
      state
    else
      Logger.warning("opencode runner: cannot resume #{run_id} yet: #{inspect(failures)}")
      schedule(state, {:resume, run_id}, {:resume_interrupted, run_id}, @evaluate_retry)
    end
  end

  defp resume_if_interrupted(run_id, session) do
    with {:ok, messages} <- Client.messages(session) do
      if Feed.interrupted?(messages), do: resume_session(run_id, session, messages), else: :ok
    end
  end

  # The resume prompt's id follows from where the session stopped, so a second resume of the same stop, sent
  # before the server lists the first as under way, is the same message and does nothing.
  defp resume_session(run_id, session, messages) do
    Logger.info("opencode runner: resuming #{run_id} session #{session}")
    id = "msg_resume" <> hex(List.last(messages)["id"] || session)

    with {:ok, _} <- Client.prompt(session, %{id: id, text: "", resume: true}), do: :ok
  end

  # Only what the server says is gone is dropped: when it cannot list the forms of a session, every question stays.
  defp drop_gone_forms(state, run_id) do
    run = state.runs[run_id]
    listed = Enum.map(run.sessions, &Client.forms/1)

    # A form that went with an old opencode process is never listed again, so its question would keep the run
    # waiting: when the server cannot say, it is asked again later.
    if Enum.all?(listed, &match?({:ok, forms} when is_list(forms), &1)) do
      drop_unlisted_forms(state, run_id, run, listed)
    else
      Logger.warning("opencode runner: cannot list the forms of #{run_id} yet")
      schedule(state, {:gone_forms, run_id}, {:drop_gone_forms, run_id}, @evaluate_retry)
    end
  end

  defp drop_unlisted_forms(state, run_id, run, listed) do
    open = for {:ok, forms} <- listed, form <- forms, into: MapSet.new(), do: form["id"]

    questions =
      Map.reject(run.questions, fn {qid, q} ->
        is_map(q["form"]) and not q["answered"] and not MapSet.member?(open, qid)
      end)

    if questions == run.questions do
      state
    else
      open? = Enum.any?(questions, fn {_, q} -> !q["answered"] end)
      status = if run.status == :waiting_for_input and not open?, do: :running, else: run.status

      Runs.withdraw_questions(run_id, Map.keys(run.questions) -- Map.keys(questions))

      if status == :running and run.status != :running, do: Runs.set_run_state(run_id, :running)
      save(state, run_id, %{run | questions: questions, status: status})
    end
  end

  defp status_atom("settled"), do: :settled
  defp status_atom("waiting_for_input"), do: :waiting_for_input
  defp status_atom(_), do: :running

  defp atomize_settled(%{} = s),
    do: %{outcome: s["outcome"], summary: s["summary"], error: s["error"]}

  defp atomize_settled(_), do: nil

  # ─── Feeds ───────────────────────────────────────────────────────────────

  defp track_session(state, sid, run_id, role, listed \\ false) do
    session = %{
      run_id: run_id,
      role: role,
      listed: listed,
      sent: %{},
      cursor: nil,
      open: [],
      attached: false,
      shells: %{},
      live: %{"busy" => false, "streaming" => nil, "output" => %{}, "inbox" => []}
    }

    %{state | sessions: Map.put_new(state.sessions, sid, session)}
  end

  defp update_session(state, sid, fun) do
    case state.sessions[sid] do
      nil -> state
      session -> put_in(state.sessions[sid], fun.(session))
    end
  end

  # Reads what changed in the session and reports it: all messages with the live state the first time (a snapshot),
  # then the new messages and the open ones that changed. Messages after the cursor are new; a message stays open
  # (read again by id) until it completes.
  defp refresh(state, sid) do
    with %{} = session <- state.sessions[sid],
         {:ok, new, cursor} <- Client.messages_after(sid, session.cursor) do
      new_ids = MapSet.new(new, & &1["id"])
      {reread, retry, gone} = reread(sid, session.open, new_ids)
      messages = Enum.map(reread ++ new, &Feed.clean/1)
      hashes = Map.new(messages, &{&1["id"], :erlang.phash2(&1)})
      changed = Enum.reject(messages, &(session.sent[&1["id"]] == hashes[&1["id"]]))

      cond do
        not session.attached ->
          feed(session, sid, %{
            "type" => "snapshot",
            "messages" => messages,
            "live" => session.live
          })

        changed != [] ->
          feed(session, sid, %{"type" => "update", "messages" => changed, "live" => session.live})

        true ->
          :ok
      end

      open = Enum.uniq(retry ++ open_ids(session.open -- gone, messages))

      # Only an open message is read again: what was sent of the others is not needed any more.
      state =
        put_in(state.sessions[sid], %{
          session
          | sent: session.sent |> Map.merge(hashes) |> Map.take(open),
            cursor: cursor,
            open: open,
            attached: true
        })

      if retry == [], do: state, else: retry_refresh(state, sid, :reread_failed)
    else
      {:error, reason} -> retry_refresh(state, sid, reason)
      _ -> state
    end
  end

  # The last event of a session may be the only one that would read its end: a failed read is tried again, also
  # after the run settled.
  defp retry_refresh(state, sid, reason) do
    Logger.warning("opencode runner: cannot read #{sid} yet: #{inspect(reason)}")
    schedule(state, {:refresh, sid}, {:refresh, sid}, @evaluate_retry)
  end

  # The open messages as they are now, but for those the new page holds already; one that is gone is dropped.
  # Returns the messages read, the ids to read again and the ids that are gone: one that could not be read stays
  # open, whatever came after it; one the server no longer has is dropped.
  defp reread(sid, open, new_ids) do
    open
    |> Enum.reject(&MapSet.member?(new_ids, &1))
    |> Enum.reduce({[], [], []}, fn id, {read, retry, gone} ->
      case Client.message(sid, id) do
        {:ok, message} -> {read ++ [message], retry, gone}
        {:error, %Error{status: 404}} -> {read, retry, gone ++ [id]}
        {:error, _} -> {read, retry ++ [id], gone}
      end
    end)
  end

  defp open_ids(open, messages) do
    Enum.reduce(messages, open, fn message, open ->
      cond do
        message["type"] == "idle" -> []
        Feed.open?(message) -> Enum.uniq(open ++ [message["id"]])
        true -> List.delete(open, message["id"])
      end
    end)
  end

  defp live(state, sid, fun) do
    case state.sessions[sid] do
      nil ->
        state

      session ->
        state = put_in(state.sessions[sid].live, fun.(session.live))
        schedule(state, {:live, sid}, {:flush_live, sid}, @live_interval)
    end
  end

  defp stream(live, message_id, key, delta) do
    streaming =
      case live["streaming"] do
        %{"message" => ^message_id} = s -> s
        _ -> %{"message" => message_id, "text" => "", "reasoning" => ""}
      end

    %{live | "busy" => true, "streaming" => Map.update!(streaming, key, &(&1 <> (delta || "")))}
  end

  # A call reports progress more than once: a shell that is watched already keeps its cursor, or its output would
  # be read, and shown, again from the start.
  defp watch_shell(state, sid, call_id, shell) do
    watched = %{shell: shell, cursor: 0}

    state
    |> update_session(sid, fn session ->
      shells =
        Map.update(session.shells, call_id, watched, fn
          %{shell: ^shell} = known -> known
          _other -> watched
        end)

      %{session | shells: shells}
    end)
    |> schedule({:shells, sid}, {:poll_shells, sid}, @shell_interval)
  end

  defp poll_shells(state, sid) do
    with %{run_id: run_id, shells: shells} when shells != %{} <- state.sessions[sid] do
      cwd = state.runs[run_id].cwd

      state =
        Enum.reduce(shells, state, fn {call_id, %{shell: shell, cursor: cursor}}, state ->
          case Client.shell_output(shell, cwd, cursor) do
            {:ok, %{"output" => output, "cursor" => next}} when output != "" ->
              state
              |> update_session(sid, &put_in(&1.shells[call_id].cursor, next))
              |> live(sid, fn live ->
                previous = live["output"][call_id] || ""
                output = Conductor.Text.last_bytes(previous <> output, @output_max)
                %{live | "output" => Map.put(live["output"], call_id, output)}
              end)

            _ ->
              state
          end
        end)

      schedule(state, {:shells, sid}, {:poll_shells, sid}, @shell_interval)
    else
      _ -> state
    end
  end

  defp schedule(state, key, message, after_ms) do
    if Map.has_key?(state.timers, key) do
      state
    else
      %{state | timers: Map.put(state.timers, key, Process.send_after(self(), message, after_ms))}
    end
  end

  defp feed(session, sid, event), do: Runs.record_feed(session.run_id, sid, session.role, event)

  # ─── Event streams ───────────────────────────────────────────────────────

  # One stream for the whole server: opencode sends every stream every session's events, whatever its location.
  defp ensure_stream(state) do
    events? = Keyword.get(Application.get_env(:conductor, Conductor.OpenCode, []), :events, true)

    if state.stream || not events? do
      state
    else
      runner = self()
      %{state | stream: spawn_link(fn -> stream_events(runner) end)}
    end
  end

  # Ends with the reason the stream ended (the runner logs it and reconnects), not with a crash report.
  defp stream_events(runner) do
    Client.event_request()
    |> Req.get(
      into: fn {:data, data}, {req, resp} ->
        # The first data says the stream is connected: from then on no event is missed.
        unless Req.Response.get_private(resp, :connected, false),
          do: send(runner, {:stream_connected, self()})

        buffer = Req.Response.get_private(resp, :sse_buffer, "") <> data
        {events, rest} = split_events(buffer)
        for event <- events, do: send(runner, {:opencode_event, event})

        resp =
          resp
          |> Req.Response.put_private(:connected, true)
          |> Req.Response.put_private(:sse_buffer, rest)

        {:cont, {req, resp}}
      end
    )
    |> case do
      {:error, exception} -> exit({:shutdown, Exception.message(exception)})
      {:ok, %{status: status}} -> exit({:shutdown, "closed (HTTP #{status})"})
    end
  end

  @doc false
  def split_events(buffer) do
    {complete, [rest]} = buffer |> String.split("\n\n") |> Enum.split(-1)

    events =
      for block <- complete,
          data =
            for(line <- String.split(block, "\n"), String.starts_with?(line, "data:"), do: line),
          data != [],
          json =
            Enum.map_join(
              data,
              "\n",
              &String.trim_leading(String.replace_prefix(&1, "data:", ""))
            ),
          {:ok, event} <- [JSON.decode(json)],
          do: event

    {events, rest}
  end

  # ─── Helpers ─────────────────────────────────────────────────────────────

  defp put_run(state, run_id, run), do: %{state | runs: Map.put(state.runs, run_id, run)}

  # Keeps the run in memory and in the head session's metadata, which outlives Phoenix. A failed write is tried
  # again with the run as it is then, so a restart does not bring back what was already acknowledged.
  defp save(state, run_id, run) do
    state |> put_run(run_id, run) |> write_metadata(run_id)
  end

  defp write_metadata(state, run_id) do
    run = state.runs[run_id]

    case Client.update_session(run.head, %{metadata: %{"conductor" => metadata(run_id, run)}}) do
      {:ok, _} ->
        state

      {:error, reason} ->
        Logger.warning("opencode runner could not save #{run_id}: #{inspect(reason)}")
        schedule(state, {:save, run_id}, {:save, run_id}, @evaluate_retry)
    end
  end

  defp metadata(run_id, run) do
    %{
      "run_id" => run_id,
      "models" => run.models,
      "status" => Atom.to_string(run.status),
      "settled" => run.settled,
      "aborted" => run.aborted,
      "stopped" => run.stopped,
      "questions" => run.questions
    }
  end

  defp session_id(run_id), do: "ses_cdr" <> hex(run_id)
  defp hex(text), do: Base.encode16(text, case: :lower)
  defp new_message_id, do: "msg_cdr" <> hex(:crypto.strong_rand_bytes(10))
end
