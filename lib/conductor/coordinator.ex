defmodule Conductor.Coordinator do
  @moduledoc """
  Moves runs through their lifecycle and keeps at most `max_concurrent` of them busy.

  The database is the queue: `picked_up` runs wait for a slot, the highest priority first, and `provisioning`, `running` and `handing_off` runs
  hold one (a run waiting for a human does not). Provisioning and hand-off run as tasks under `Conductor.Jobs`; both
  are idempotent, so on start the Coordinator reconciles the database with the runner (`Runner.runs/0`) and simply
  re-runs whatever was interrupted.
  """
  use GenServer
  require Logger
  alias Conductor.{Config, GitHub, Prompt, Runs, Workspace}
  alias Conductor.GitHub.AutoMerge
  alias Conductor.OpenCode.Runner
  alias Conductor.Runs.Run

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Queues a new run for an issue, unless one is already open."
  def enqueue(project, issue_key, snapshot),
    do: call({:enqueue, project, issue_key, snapshot})

  @doc "Queues the next attempt of a failed run's issue, with a fresh issue snapshot when GitHub answers."
  def retry(run_id) do
    run = Runs.get_run!(run_id)

    if Runs.retryable?(run) do
      snapshot =
        case GitHub.issue(run.project, GitHub.number(run.issue_key)) do
          {:ok, snapshot} -> snapshot
          {:error, _} -> run.issue_snapshot
        end

      call({:retry, run_id, snapshot})
    else
      {:error, if(Run.terminal?(run), do: :not_retryable, else: :still_open)}
    end
  end

  def abort(run_id), do: call({:abort, run_id}, 30_000)

  @doc """
  Answers a question: for an opencode form, a reply with a value per field key (`%{"q0" => "Grace"}`); for
  Conductor's own question (the agent ended without a verdict), text.
  """
  def answer(run_id, qid, answer) do
    with %{answered_at: nil} = question <-
           Runs.get_question(run_id, qid) || {:error, :unknown_question},
         :ok <- Runner.answer(run_id, qid, answer) do
      text =
        if is_map(answer),
          do: Conductor.OpenCode.Feed.reply_text(question.form, answer),
          else: answer

      Runs.answer_question(question, text)
    else
      %{answered_at: _} -> {:error, :already_answered}
      error -> error
    end
  end

  @doc """
  Messages a running head agent, or resumes an in-review run in its original conversation after checking its PR.
  Running agents read messages after their tools. Returns the id of the opencode message.
  """
  def message(run_id, text),
    do: call({:message, run_id, text}, 60_000)

  @doc "Syncs the board, follows up on Codex reviews and marks runs done only on GitHub confirmation."
  def sync_review(run_id), do: call({:sync_review, run_id}, 60_000)

  @doc "Approve one repair of the reviewed commit shown on the run page, including its follow-up review."
  def resolve_once(run_id, head), do: call({:resolve_once, run_id, head}, 60_000)

  # The pages are served while the Coordinator starts (after opencode) or restarts with it.
  defp call(message, timeout \\ 5_000) do
    GenServer.call(__MODULE__, message, timeout)
  catch
    :exit, {:noproc, _} -> {:error, "Conductor is still starting; try again in a moment."}
  end

  def pump, do: GenServer.cast(__MODULE__, :pump)

  ## Server

  @impl true
  def init(nil), do: {:ok, %{jobs: %{}}, {:continue, :reconcile}}

  @impl true
  def handle_continue(:reconcile, state) do
    # The runner goes on while the runs are reconciled: what it answers is as of this time.
    asked_at = DateTime.utc_now(:second)

    known =
      case Runner.runs() do
        %{} = runs ->
          Map.new(runs, fn {run_id, run} -> {run_id, Map.put(run, :asked_at, asked_at)} end)

        error ->
          Logger.error("coordinator: runner sync failed: #{inspect(error)}")
          %{}
      end

    state =
      Enum.reduce(
        Runs.list_by_status(~w(provisioning running waiting_for_input handing_off)a),
        state,
        fn run, state ->
          reconcile(run, known[run.id], state)
        end
      )

    {:noreply, pump(state)}
  end

  @impl true
  def handle_call({:enqueue, project, issue_key, snapshot}, _from, state) do
    if Runs.open_issue_keys([issue_key]) == [] do
      result = Runs.create_run(project, issue_key, snapshot)
      {:reply, result, pump(state)}
    else
      {:reply, {:error, :already_open}, state}
    end
  end

  def handle_call({:retry, run_id, snapshot}, _from, state) do
    run = Runs.get_run!(run_id)

    cond do
      not Run.terminal?(run) -> {:reply, {:error, :still_open}, state}
      not Runs.retryable?(run) -> {:reply, {:error, :not_retryable}, state}
      Runs.open_issue_keys([run.issue_key]) != [] -> {:reply, {:error, :already_open}, state}
      true -> {:reply, Runs.create_run(run.project, run.issue_key, snapshot), pump(state)}
    end
  end

  def handle_call({:sync_review, run_id}, _from, state) do
    {:reply, refresh_review(Runs.get_run!(run_id)), state}
  end

  def handle_call({:resolve_once, run_id, head}, _from, state) do
    run = Runs.get_run!(run_id)

    result =
      with %Run{status: :completed, project: %{enabled: true}} <- run,
           %{"status" => "manual", "head" => ^head, "pr" => number, "base" => base}
           when is_binary(head) <- Runs.conflict(run_id) do
        refresh_review(run, %{"pr" => number, "base" => base, "head" => head})
      else
        _ -> {:error, :stale_conflict}
      end

    {:reply, result, state}
  end

  def handle_call({:message, run_id, text}, _from, state) do
    run = Runs.get_run!(run_id)

    result =
      cond do
        # A failed run goes on without a message too: the agent picks up where it stopped.
        run.status == :failed -> continue_failed(run, String.trim(text))
        String.trim(text) == "" -> {:error, :empty_message}
        run.status == :completed -> resume_review(run, text)
        run.status == :running -> send_message(run.id, text)
        true -> {:error, :not_messageable}
      end

    {:reply, result, state}
  end

  def handle_call({:abort, run_id}, _from, state) do
    run = Runs.get_run!(run_id)

    result =
      case run.status do
        status when status in ~w(picked_up provisioning)a ->
          Runs.abort(run)

        status when status in ~w(running waiting_for_input)a ->
          # The runner settles the run as failed; the hand-off then marks it so.
          case Runner.abort(run_id) do
            :ok ->
              {:ok, :aborting}

            {:error, reason} ->
              Logger.warning("coordinator: runner abort of #{run_id} failed: #{inspect(reason)}")
              Runs.abort(run)
          end

        _ ->
          {:error, :not_abortable}
      end

    {:reply, result, pump(state)}
  end

  @impl true
  def handle_cast(:pump, state), do: {:noreply, pump(state)}

  @impl true
  def handle_info({:run_settled, run_id, settled}, state) do
    case Runs.get_run(run_id) do
      %Run{} = run ->
        {:noreply, settle(run, settled, state)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({ref, result}, %{jobs: jobs} = state) when is_map_key(jobs, ref) do
    Process.demonitor(ref, [:flush])
    {{kind, run_id}, jobs} = Map.pop(jobs, ref)

    case result do
      :ok -> :ok
      {:error, reason} -> fail(run_id, kind, reason)
      other -> fail(run_id, kind, other)
    end

    {:noreply, pump(%{state | jobs: jobs})}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{jobs: jobs} = state)
      when is_map_key(jobs, ref) do
    {{kind, run_id}, jobs} = Map.pop(jobs, ref)
    fail(run_id, kind, Exception.format_exit(reason))
    {:noreply, pump(%{state | jobs: jobs})}
  end

  def handle_info(_message, state), do: {:noreply, state}

  ## Lifecycle

  defp reconcile(%Run{status: :provisioning} = run, _known, state),
    do: start_provision(run, state)

  defp reconcile(%Run{status: :handing_off} = run, _known, state), do: start_handoff(run, state)

  # Running or waiting, but the runner never got (or lost) the run: provision again, which re-sends start_run.
  defp reconcile(run, nil, state), do: start_provision(run, state)

  defp reconcile(run, %{status: :settled, settled: settled}, state) do
    settle(run, settled, state)
  end

  defp reconcile(run, %{status: status, questions: questions} = known, state) do
    Runs.sync_questions(run.id, questions, known.asked_at)
    Runs.set_run_state(run.id, status, known.asked_at)
    state
  end

  defp settle(run, settled, state) do
    case Runs.settle(run, Map.take(settled, [:outcome, :summary, :error])) do
      {:ok, run} -> start_handoff(run, state)
      {:error, _} -> state
    end
  end

  defp pump(state) do
    settings = Config.get_settings()

    if Runs.active_count() < settings.max_concurrent do
      case Runs.next_queued() do
        nil ->
          state

        run ->
          case Runs.pump(run) do
            {:ok, run} -> pump(start_provision(run, state))
            {:error, _} -> state
          end
      end
    else
      state
    end
  end

  defp start_provision(run, state),
    do: start_job(state, {:provision, run.id}, fn -> provision(run.id) end)

  defp start_handoff(run, state),
    do: start_job(state, {:handoff, run.id}, fn -> hand_off(run.id) end)

  defp start_job(state, key, fun) do
    if key in Map.values(state.jobs) do
      state
    else
      task = Task.Supervisor.async_nolink(Conductor.Jobs, fun)
      put_in(state.jobs[task.ref], key)
    end
  end

  defp fail(run_id, kind, reason) do
    message = Conductor.Reason.text(reason)
    Logger.error("coordinator: #{kind} of #{run_id} failed: #{message}")

    case Runs.get_run(run_id) do
      %Run{} = run ->
        Runs.fail(run, %{error: message})

      nil ->
        :ok
    end
  end

  ## Jobs

  defp provision(run_id) do
    run = Runs.get_run!(run_id)
    project = run.project
    repo = project.repo

    number = GitHub.number(run.issue_key)

    with {:ok, _} <- GitHub.transition(project, number, project.active_status),
         {:ok, ws} <- Workspace.provision(repo, Integer.to_string(number), run.issue_snapshot),
         {:ok, run} <- Runs.set_workspace_path(run, %{workspace_path: ws.path}),
         {:ok, run} <- Runs.set_branch(run, %{branch: ws.branch}),
         :ok <- record_setup(run, ws.setup_output),
         # A run that is provisioned again keeps the models it started with: its subagents are declared on them,
         # and the settings may have changed since.
         models when is_map(models) <-
           run.models || Config.run_models(Config.get_settings()) ||
             {:error, "no head model configured"},
         _ <- Conductor.Classification.persist(run),
         prompt = Prompt.render(run.issue_snapshot, project, ws.branch, ws.base, run.id),
         # Setup is complete before the runner reports on the run: its first state can arrive before
         # start_run returns, so advancing after it would lose that. The models are kept on the run before
         # they are sent.
         _ <- Runs.provision_end(Runs.get_run!(run_id), %{models: models}),
         {:ok, _} <- Runner.start_run(run.id, ws.path, prompt, models) do
      case Runs.get_run!(run_id) do
        %Run{status: :failed} -> Runner.abort(run_id)
        _ -> :ok
      end

      :ok
    end
  end

  defp hand_off(run_id) do
    run = Runs.get_run!(run_id)
    repo = run.project.repo

    case run.outcome do
      "completed" ->
        number = GitHub.number(run.issue_key)
        title = "[##{number}] #{run.issue_snapshot["summary"]}"
        base = Workspace.base_branch(repo, run.workspace_path)

        with {:ok, true} <- GitHub.branch_exists?(repo, run.branch),
             {:ok, url} <-
               handoff_pr(run, base, title),
             {:ok, _} <- GitHub.transition(run.project, number, run.project.handoff_status) do
          Runs.complete(run, %{pr_url: url})
          :ok
        else
          {:ok, false} -> {:error, "the agent finished, but branch #{run.branch} was not pushed"}
          error -> error
        end

      _ ->
        Runs.hand_off_failed(run, %{error: run.error || "the run failed"})
        :ok
    end
  end

  defp handoff_pr(%Run{pr_url: nil} = run, base, title),
    do: GitHub.find_or_create_pr(run.project.repo, run.branch, base, title, pr_description(run))

  defp handoff_pr(run, _base, _title) do
    case GitHub.pull_request(run.project.repo, run.pr_url) do
      {:ok, %{"state" => "open", "merged" => false}} ->
        with :ok <- finish_review_fix(run), do: {:ok, run.pr_url}

      {:ok, %{"merged" => true}} ->
        {:ok, run.pr_url}

      {:ok, _} ->
        {:error, :pr_closed}

      error ->
        error
    end
  end

  defp finish_review_fix(run) do
    case Runs.review_fix(run.id) do
      %{"status" => "fixing", "attempt" => previous} = fix ->
        head =
          Workspace.review_fix_head(run.project.repo, run.workspace_path, run.branch, previous)

        status = if head, do: "pushed", else: "unchanged"
        Runs.record_review_fix(run.id, Map.merge(fix, %{"pushed" => head, "status" => status}))

      _ ->
        :ok
    end
  end

  defp send_message(run_id, text), do: Runner.message(run_id, text)

  defp refresh_review(run, approval \\ nil)

  defp refresh_review(%Run{status: :completed} = run, approval) do
    case GitHub.pull_request(run.project.repo, run.pr_url) do
      {:ok, %{"merged" => true}} ->
        mark_merged(run)

      {:ok, %{"state" => "open", "number" => number}} ->
        with {:ok, review} <- GitHub.review(run.project, GitHub.number(run.issue_key), number) do
          sync_open_pr(run, number, review, approval)
        end

      {:ok, _closed} ->
        with {:ok, _} <- fix_status(run, Runs.review_fix(run.id), nil, %{}) do
          conflict_status(run, Runs.conflict(run.id), nil)
        end

      error ->
        error
    end
  end

  defp refresh_review(run, _approval), do: {:ok, run}

  defp sync_open_pr(run, number, pr, approval) do
    repo = run.project.repo
    base = Workspace.base_branch(repo, run.workspace_path)
    conflict = Runs.conflict(run.id)

    automatic? =
      run.project.resolve_conflicts or Application.get_env(:conductor, :resolve_conflicts, false)

    sha = pr["headRefOid"]
    scope = %{"pr" => number, "base" => base, "head" => sha}
    fix = if run.project.fix_codex_findings, do: review_fix(run.id, number, base)
    resolve? = automatic? or conflict["approval"] == scope
    review? = automatic? or conflict["approval"] == %{scope | "head" => conflict["attempt"]}

    action =
      if run.project.enabled,
        do: AutoMerge.action(pr, run.branch, base, conflict, fix),
        else: :wait

    case {action, pr} do
      # Only persist permission after a fresh GitHub read. If queued, the same checks
      # run again before the agent starts and before requesting its follow-up review.
      {{:resolve, base_sha}, _} when approval == scope ->
        resolve_conflict(run, number, pr, base_sha, Map.put(conflict, "approval", scope))

      _ when not is_nil(approval) ->
        {:error, :stale_conflict}

      {{:fix_findings, findings}, _} ->
        with {:ok, _} <- conflict_status(run, conflict, nil) do
          fix_findings(run, scope, findings, fix)
        end

      {:review_fix, _} ->
        with :ok <- GitHub.request_review(repo, number, pr) do
          fix_status(run, fix, "review_requested", %{"requested" => sha})
        end

      {{:resolve_finding, id}, _} ->
        # Re-read the review and all discussions before resolving another thread or merging.
        with :ok <- GitHub.resolve_review_thread(id) do
          fix_status(run, fix, nil, %{"threads" => Map.delete(fix["threads"], id)})
        end

      {:merge, _} ->
        with :ok <- GitHub.merge_pull_request(repo, number, sha) do
          mark_merged(run)
        end

      {{:resolve, base_sha}, _} when resolve? ->
        resolve_conflict(run, number, pr, base_sha, conflict)

      {{:resolve, _}, _} ->
        conflict_status(run, conflict, "manual", Map.put(scope, "approval", nil))

      {:review_resolution, _} when review? ->
        review_resolution(run, number, pr, conflict)

      {_, %{"mergeStateStatus" => "DIRTY", "baseRefName" => ^base}} ->
        status = if conflict["attempt"] == sha, do: "unresolved", else: "blocked"
        conflict_status(run, conflict, status, %{"base" => base})

      _ ->
        with {:ok, _} <- conflict_status(run, conflict, nil) do
          if fix["status"] in ["queued", "workspace", "blocked"] or (fix && is_nil(pr)) do
            fix_status(run, fix, nil, %{})
          else
            {:ok, run}
          end
        end
    end
  end

  defp review_fix(run_id, number, base) do
    case Runs.review_fix(run_id) do
      fix when map_size(fix) == 0 -> fix
      %{"pr" => ^number, "base" => ^base} = fix -> fix
      _ -> nil
    end
  end

  defp fix_findings(run, %{"pr" => number, "head" => sha} = scope, findings, previous) do
    threads = Map.new(findings, &{&1.id, &1.comment_id})

    attempt = %{
      "status" => "fixing",
      "pr" => number,
      "base" => scope["base"],
      "attempt" => sha,
      "threads" => Map.merge(previous["threads"] || %{}, threads),
      "pushed" => nil,
      "requested" => nil
    }

    start_repair(run, previous, scope, attempt, &Runs.record_review_fix/2, fn ->
      Runner.fix_findings(run.id, sha, Prompt.fix_findings(run, number, sha, findings))
    end)
  end

  defp fix_status(run, previous, status, fields),
    do: review_status(run, previous, status, fields, &Runs.record_review_fix/2)

  defp resolve_conflict(run, number, pr, base_sha, previous) do
    sha = pr["headRefOid"]
    base = %{"base" => pr["baseRefName"]}

    conflict =
      Map.merge(base, %{
        "status" => "resolving",
        "base_sha" => base_sha,
        "attempt" => sha,
        "requested" => nil
      })

    start_repair(run, previous, base, conflict, &Runs.record_conflict/2, fn ->
      Runner.resolve_conflict(run.id, sha, Prompt.resolve_conflict(run, number, conflict))
    end)
  end

  # Reserve the reviewed commit before dispatch. A rejected turn must release the
  # reservation so that the next poll can try again after rechecking GitHub.
  defp start_repair(run, previous, scope, attempt, record, resume) do
    sha = attempt["attempt"]

    with :ok <- review_resumable(run),
         true <- Workspace.matches_pr?(run.project.repo, run.workspace_path, run.branch, sha),
         :ok <- record.(run.id, Map.merge(previous, attempt)) do
      case start_review_turn(run, resume) do
        {:ok, _} ->
          {:ok, Runs.get_run!(run.id)}

        {:error, _} = error ->
          record.(run.id, previous |> Map.merge(scope) |> Map.put("status", "blocked"))
          error
      end
    else
      {:error, :concurrency_limit} -> review_status(run, previous, "queued", scope, record)
      {:error, :workspace_unavailable} -> review_status(run, previous, "workspace", scope, record)
      false -> review_status(run, previous, "workspace", scope, record)
      error -> error
    end
  end

  defp review_resolution(run, number, pr, conflict) do
    sha = pr["headRefOid"]
    path = run.workspace_path
    repo = run.project.repo

    cond do
      conflict["requested"] == sha ->
        conflict_status(run, conflict, "review_requested")

      conflict["requested"] != nil ->
        conflict_status(run, conflict, nil)

      Workspace.matches_pr?(repo, path, run.branch, sha) and
          Workspace.includes_merge?(path, sha, conflict["attempt"], conflict["base_sha"]) ->
        with :ok <- GitHub.request_review(repo, number, pr) do
          conflict_status(run, conflict, "review_requested", %{"requested" => sha})
        end

      true ->
        conflict_status(run, conflict, "workspace")
    end
  end

  defp conflict_status(run, previous, status, fields \\ %{}),
    do: review_status(run, previous, status, fields, &Runs.record_conflict/2)

  defp review_status(run, previous, status, fields, record) do
    updated = previous |> Map.merge(fields) |> Map.put("status", status)

    if updated == previous or (previous == %{} and is_nil(status)) do
      {:ok, run}
    else
      with :ok <- record.(run.id, updated), do: {:ok, run}
    end
  end

  defp mark_merged(run) do
    # A board permission/configuration failure must not leave a merged PR messageable.
    with {:ok, merged} <- Runs.merge(run) do
      case GitHub.transition(run.project, GitHub.number(run.issue_key), run.project.done_status) do
        {:ok, _} ->
          {:ok, merged}

        {:error, reason} ->
          Logger.warning(
            "coordinator: #{run.id} merged, but moving its issue to Done failed: #{inspect(reason)}"
          )

          {:error, reason}
      end
    end
  end

  defp resume_review(run, text) do
    with {:ok, pr} <- GitHub.pull_request(run.project.repo, run.pr_url),
         :ok <- review_pr_open(run, pr),
         :ok <- review_resumable(run) do
      start_review_turn(run, fn -> Runner.resume(run.id, text) end)
    end
  end

  defp start_review_turn(run, resume) do
    with {:ok, _} <-
           GitHub.transition(run.project, GitHub.number(run.issue_key), run.project.active_status),
         {:ok, running} <- Runs.resume_review(run) do
      case resume.() do
        {:ok, id} ->
          {:ok, id}

        {:error, _} = error ->
          Runs.return_to_review(running)
          GitHub.transition(run.project, GitHub.number(run.issue_key), run.project.handoff_status)
          error
      end
    end
  end

  # The failed conversation goes on in its workspace: with the message as new input, or without one from where it
  # stopped (opencode's resume). The runner refuses an empty one when the agent had finished rather than failed.
  defp continue_failed(run, text) do
    with :ok <- continuable(run),
         {:ok, running} <- Runs.continue(run) do
      case Runner.resume(run.id, text) do
        {:ok, id} ->
          {:ok, id}

        {:error, _} = error ->
          Runs.fail(running, %{error: run.error})
          error
      end
    end
  end

  defp continuable(run) do
    cond do
      not Runs.continuable?(run) ->
        {:error, :not_continuable}

      Runs.active_count() >= Config.get_settings().max_concurrent ->
        {:error, :concurrency_limit}

      not is_binary(run.workspace_path) or not File.dir?(run.workspace_path) ->
        {:error, :workspace_unavailable}

      true ->
        :ok
    end
  end

  defp review_pr_open(run, %{"merged" => true}) do
    # Reject feedback even if updating the board fails; GitHub is authoritative.
    mark_merged(run)
    {:error, :pr_merged}
  end

  defp review_pr_open(_run, %{"state" => "open", "merged" => false}), do: :ok
  defp review_pr_open(_run, _pr), do: {:error, :pr_closed}

  defp review_resumable(run) do
    cond do
      run.status != :completed ->
        {:error, :pr_merged}

      Runs.active_count() >= Config.get_settings().max_concurrent ->
        {:error, :concurrency_limit}

      not is_binary(run.workspace_path) or not File.dir?(run.workspace_path) ->
        {:error, :workspace_unavailable}

      true ->
        :ok
    end
  end

  defp record_setup(_run, nil), do: :ok

  defp record_setup(run, output) do
    if String.trim(output) != "" do
      Runs.record_note(run.id, "setup", %{"title" => "Setup script", "text" => output})
    end
  end

  defp pr_description(run) do
    summary = (run.summary || "") |> String.replace(~r/\n*\s*DONE\s*\z/, "") |> String.trim()

    "#{summary}\n\nCloses ##{GitHub.number(run.issue_key)}\n\n---\nOpened by Conductor (run #{run.id})."
  end
end
