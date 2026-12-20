defmodule Conductor.Runs do
  @moduledoc """
  Runs, their persisted transcripts, and their questions.

  Changes are broadcast on `"runs"` (`{:run_updated, run}`) and `"run:<id>"` (`{:run_updated, run}`,
  `{:agent_event, payload}`, `{:question, question}`). A conversation's feed (see `record_feed/4`) is a `snapshot`
  (all its opencode messages and its live state) and then `update`s (the messages that are new or changed, and the
  live state). Messages are persisted, upserted by `(run_id, conversation, entry)`; the live state only travels over
  PubSub.
  """
  use Ash.Domain
  require Ash.Query
  import Ecto.Query
  require Logger
  alias Conductor.Repo
  alias Conductor.Runs.{Event, Question, Run}

  resources do
    resource Run
    resource Run.Version
    resource Question
    resource Event
  end

  @pubsub Conductor.PubSub
  @active ~w(provisioning running handing_off)a

  def subscribe, do: Phoenix.PubSub.subscribe(@pubsub, "runs")
  def subscribe(run_id), do: Phoenix.PubSub.subscribe(@pubsub, "run:" <> run_id)
  def unsubscribe(run_id), do: Phoenix.PubSub.unsubscribe(@pubsub, "run:" <> run_id)

  ## Runs

  @status_groups %{
    all: nil,
    running: ~w(running provisioning handing_off)a,
    waiting: ~w(waiting_for_input)a,
    completed: ~w(completed)a,
    merged: ~w(merged)a,
    failed: ~w(failed)a,
    picked_up: ~w(picked_up)a
  }

  @doc "The filter groups of the runs list, in display order."
  def status_groups, do: [:all, :running, :waiting, :completed, :merged, :failed, :picked_up]

  @doc """
  The newest 200 runs in a status group (`:all` for every status) whose id or issue summary contains `text`,
  case-insensitive.
  """
  def filter_runs(group, text \\ "") do
    Run
    |> filter_query(group, text)
    |> Ash.Query.sort(inserted_at: :desc, id: :desc)
    |> Ash.Query.limit(200)
    |> Ash.Query.load(:project)
    |> Ash.read!()
  end

  @doc "How many runs `filter_runs/2` matches, without the limit."
  def count_runs(group, text \\ ""), do: Run |> filter_query(group, text) |> Ash.count!()

  @doc "The true number of runs per status group, as a map keyed by `status_groups/0`."
  def group_counts, do: Map.new(status_groups(), &{&1, count_runs(&1)})

  @doc "Whether a run belongs to the status group and matches the text, as `filter_runs/2` would say."
  def matches?(%Run{} = run, group, text) do
    needle = text |> String.trim() |> String.downcase()
    summary = (run.issue_snapshot || %{})["summary"] || ""

    group_statuses = Map.fetch!(@status_groups, group)

    (is_nil(group_statuses) or run.status in group_statuses) and
      (needle == "" or String.contains?(String.downcase(run.id), needle) or
         String.contains?(String.downcase(to_string(summary)), needle))
  end

  defp filter_query(query, group, text) do
    query =
      case Map.fetch!(@status_groups, group) do
        nil -> query
        statuses -> Ash.Query.filter(query, status in ^statuses)
      end

    case String.trim(text) do
      "" ->
        query

      text ->
        pattern = "%" <> String.replace(String.downcase(text), ~r/[\\%_]/, "\\\\\\0") <> "%"

        Ash.Query.filter(
          query,
          fragment("lower(?) like ?", id, ^pattern) or
            fragment("lower(?->>'summary') like ?", issue_snapshot, ^pattern)
        )
    end
  end

  def get_run(id), do: Ash.get!(Run, id, load: [project: :repo], not_found_error?: false)
  def get_run!(id), do: Ash.get!(Run, id, load: [project: :repo], not_found_error?: true)

  def list_by_status(statuses) do
    Run
    |> Ash.Query.filter(status in ^statuses)
    |> Ash.Query.sort([:inserted_at, :id])
    |> Ash.Query.load(project: :repo)
    |> Ash.read!()
  end

  @doc "Runs that hold a concurrency slot. A run waiting for a human does not."
  def active_count do
    Run |> Ash.Query.filter(status in ^@active) |> Ash.count!()
  end

  @doc "Runs that wait for a human to answer."
  def waiting_count do
    Run |> Ash.Query.filter(status == :waiting_for_input) |> Ash.count!()
  end

  @doc "Only the latest failed attempt of an issue can be retried."
  def retryable?(%Run{status: :failed, issue_key: key, attempt: attempt}) do
    not (Run |> Ash.Query.filter(issue_key == ^key and attempt > ^attempt) |> Ash.exists?())
  end

  def retryable?(%Run{}), do: false

  @doc """
  A failed run the agent can go on with in the same conversation: the latest attempt, and one that got as far as
  running (its models are kept when it starts). Whether there is anything to pick up again is the runner's to say.
  """
  def continuable?(%Run{models: models} = run) when is_map(models), do: retryable?(run)
  def continuable?(%Run{}), do: false

  @doc "The other runs of the same issue as `run`, the first attempt first."
  def other_attempts(%Run{id: id, issue_key: issue_key}) do
    Run
    |> Ash.Query.filter(issue_key == ^issue_key and id != ^id)
    |> Ash.Query.sort(:attempt)
    |> Ash.read!()
  end

  @doc """
  The statuses a run has had, the first first, as `%{id: id, status: status, at: at}`.
  """
  def status_history(run_id) do
    Run.Version
    |> Ash.Query.filter(version_source_id == ^run_id)
    |> Ash.Query.sort([:version_inserted_at, :id])
    |> Ash.Query.select([:id, :status, :version_inserted_at])
    |> Ash.read!()
    |> Enum.map(&%{id: &1.id, status: &1.status, at: &1.version_inserted_at})
  end

  def next_queued do
    Run
    |> Ash.Query.filter(status == :picked_up)
    |> Ash.Query.sort([:inserted_at, :id])
    |> Ash.read!()
    |> Enum.min_by(&priority_rank/1, fn -> nil end)
  end

  # The highest priority first, the oldest among equals; issues without a priority come last.
  defp priority_rank(run), do: (run.issue_snapshot || %{})["priority_rank"] || :infinity

  def open_issue_keys(keys) do
    Run
    |> Ash.Query.filter(issue_key in ^keys and status not in [:merged, :failed])
    |> Ash.Query.select(:issue_key)
    |> Ash.read!()
    |> Enum.map(& &1.issue_key)
    |> Enum.uniq()
  end

  def create_run(project, issue_key, snapshot) do
    attempt =
      (Run |> Ash.Query.filter(issue_key == ^issue_key) |> Ash.max!(:attempt) || 0) + 1

    Run
    |> Ash.Changeset.for_create(:create, %{
      id: Run.id_for(issue_key, attempt),
      issue_key: issue_key,
      attempt: attempt,
      project_id: project.id,
      issue_snapshot: snapshot
    })
    |> persist(:create)
  end

  for action <- [
        :pump,
        :provision_end,
        :wait_for_input,
        :resume,
        :settle,
        :complete,
        :resume_review,
        :continue,
        :return_to_review,
        :merge,
        :hand_off_failed,
        :abort,
        :fail,
        :set_workspace_path,
        :set_branch,
        :set_classifications,
        :clear_workspace
      ] do
    def unquote(action)(%Run{} = run, attrs \\ %{}) do
      update_action(run, unquote(action), attrs)
    end
  end

  defp update_action(run, action, attrs) do
    run
    |> Ash.Changeset.for_update(action, attrs)
    |> persist(:update)
  end

  defp persist(changeset, action), do: apply(Ash, action, [changeset])

  @doc "Failed or merged runs whose workspace is older than `days`; review workspaces are retained."
  def list_prunable(days) do
    cutoff = DateTime.utc_now() |> DateTime.add(-days, :day)

    Run
    |> Ash.Query.filter(
      status in [:merged, :failed] and not is_nil(workspace_path) and updated_at < ^cutoff
    )
    |> Ash.read!()
  end

  ## Transcript

  # Row ids break ties for entries without a runner position and are preserved on replay.
  def list_events(run_id, conversation \\ nil) do
    query =
      Event
      |> Ash.Query.filter(run_id == ^run_id)
      |> Ash.Query.sort([:conversation, :position, :id])

    query =
      if is_nil(conversation),
        do: query,
        else: Ash.Query.filter(query, conversation == ^conversation)

    query |> Ash.read!() |> Enum.reject(&empty_setup_note?/1)
  end

  defp empty_setup_note?(%{kind: "conductor.note", entry: "n:setup", payload: payload}),
    do: String.trim(payload["text"] || "") == ""

  defp empty_setup_note?(_event), do: false

  @doc "The run's conversations as `{conversation, role}`, the head first."
  def conversations(run_id) do
    # This small grouped Ecto query over the Ash resource returns only conversation/role
    # pairs ordered by first appearance, without loading the entire transcript into memory.
    Repo.all(
      from e in Event,
        where: e.run_id == ^run_id,
        where:
          not (e.kind == "conductor.note" and e.entry == "n:setup" and
                 fragment("coalesce(?->>'text', '') ~ '^[[:space:]]*$'", e.payload)),
        group_by: [e.conversation, e.role],
        order_by: [min(e.id)],
        select: {e.conversation, e.role}
    )
  end

  @doc """
  The model each conversation of the run ran on, as `%{conversation => model}` in opencode's model reference shape
  (`"providerID"`, `"id"`, and `"variant"` when one was chosen), from its first answer. A conversation that has no
  answer yet is left out.
  """
  def conversation_models(run_id) do
    # Every assistant message names its model. This narrow Ecto query reads it from the first one of each
    # conversation, without loading the transcript.
    Repo.all(
      from e in Event,
        where: e.run_id == ^run_id and e.kind == "assistant",
        distinct: e.conversation,
        order_by: [e.conversation, e.position, e.id],
        select: {e.conversation, fragment("?->'model'", e.payload)}
    )
    |> Enum.flat_map(fn {conversation, model} ->
      case message_model(%{"model" => model}) do
        nil -> []
        model -> [{conversation, model}]
      end
    end)
    |> Map.new()
  end

  @doc """
  How each conversation of the run last left off, as `%{conversation => :working | :ended | :error}`, read from its
  last message without loading the transcript. See `conversation_end/1`.
  """
  def conversation_ends(run_id) do
    Repo.all(
      from e in Event,
        where: e.run_id == ^run_id and e.kind not in ["conductor.note", "compaction"],
        distinct: e.conversation,
        order_by: [e.conversation, desc: e.position, desc: e.id],
        select: {e.conversation, e.payload}
    )
    |> Map.new(fn {conversation, message} -> {conversation, conversation_end(message)} end)
  end

  @doc """
  What a conversation's last message says about it: `:error` when its execution failed or its last answer stopped
  on an error, `:ended` when its execution finished (opencode's `idle` marker) or was interrupted, and `:working`
  otherwise (it was told something, or the agent is still answering).
  """
  def conversation_end(%{"type" => "idle", "outcome" => "failed"}), do: :error
  def conversation_end(%{"type" => "idle"}), do: :ended
  def conversation_end(%{"type" => "assistant", "error" => %{}}), do: :error
  def conversation_end(_message), do: :working

  @doc "The model an assistant message names (`\"providerID\"`, `\"id\"`, `\"variant\"`), or `nil`."
  def message_model(%{"model" => %{"providerID" => provider, "id" => id} = model})
      when is_binary(provider) and is_binary(id),
      do: Map.take(model, ["providerID", "id", "variant"])

  def message_model(_message), do: nil

  @doc """
  Conversations whose last compaction failed, as `%{conversation => error message}`: opencode records each
  compaction as a `compaction` message whose status ends `completed` or `failed`.
  """
  def compaction_failures(run_id) do
    Repo.all(
      from e in Event,
        where: e.run_id == ^run_id and e.kind == "compaction",
        distinct: e.conversation,
        order_by: [e.conversation, desc: e.position, desc: e.id],
        select: {e.conversation, e.payload}
    )
    |> Enum.flat_map(fn
      {conversation, %{"status" => "failed"} = message} ->
        [{conversation, get_in(message, ["error", "message"]) || "Compaction failed"}]

      _ ->
        []
    end)
    |> Map.new()
  end

  @doc "Adds a note from Conductor itself (such as setup output) to the run's transcript, as conversation `conductor`."
  def record_note(run_id, key, payload) do
    upsert_events([
      row(run_id, "conductor", "conductor", "n:" <> key, nil, "conductor.note", payload)
    ])

    :ok
  end

  @doc "The last merge conflict and its follow-up, retained across polls and restarts."
  def conflict(run_id), do: review_event(run_id, "conflict")

  @doc "The last automatic Codex fix, including the threads assigned to this run."
  def review_fix(run_id), do: review_event(run_id, "review_fix")

  defp review_event(run_id, key) do
    Event
    |> Ash.Query.filter(run_id == ^run_id and conversation == "conductor" and entry == ^key)
    |> Ash.Query.select(:payload)
    |> Ash.read_one!()
    |> case do
      nil -> %{}
      event -> event.payload
    end
  end

  # Unlike streaming output, the record that prevents duplicate runs must be saved
  # successfully before starting the agent.
  def record_conflict(run_id, payload),
    do: record_review_event(run_id, "conflict", :conflict_updated, payload)

  def record_review_fix(run_id, payload),
    do: record_review_event(run_id, "review_fix", :review_fix_updated, payload)

  defp record_review_event(run_id, key, tag, payload) do
    attrs = row(run_id, "conductor", "conductor", key, nil, "conductor." <> key, payload)

    with {:ok, _} <- Ash.create(Event, attrs) do
      Phoenix.PubSub.broadcast(@pubsub, "run:" <> run_id, {tag, payload})
      :ok
    end
  end

  @doc """
  Stores what changed in one conversation of a run and broadcasts it on `run:<id>` as
  `{:agent_event, %{conversation: session, role: role, event: event}}`. `event` is
  `%{"type" => "snapshot" | "update", "messages" => [...], "live" => live}`; see `Conductor.OpenCode.Runner` for
  the live state.
  """
  def record_feed(run_id, conversation, role, event) do
    persist(run_id, conversation, role, event)
    payload = %{conversation: conversation, role: role, event: event}
    Phoenix.PubSub.broadcast(@pubsub, "run:" <> run_id, {:agent_event, payload})
  end

  @doc """
  What the runner says the run is doing now: `:running` or `:waiting_for_input`. Unknown runs are ignored. A
  status the runner gave at `as_of` does not overwrite the run when it changed in a later second: the runner stores
  its own changes. (Run times are kept to the second: a change in the same second is overwritten.)
  """
  def set_run_state(run_id, status, as_of \\ nil) when status in [:running, :waiting_for_input] do
    case Ash.get!(Run, run_id, not_found_error?: false) do
      nil -> :ok
      run -> unless changed_since?(run, as_of), do: put_run_state(run, status)
    end

    :ok
  end

  defp changed_since?(_run, nil), do: false
  defp changed_since?(%Run{updated_at: nil}, _as_of), do: false

  defp changed_since?(%Run{updated_at: updated_at}, as_of),
    do: DateTime.compare(updated_at, as_of) == :gt

  defp put_run_state(run, :running), do: resume(run)
  defp put_run_state(run, :waiting_for_input), do: wait_for_input(run)

  defp persist(run_id, conversation, role, event) do
    rows = Enum.map(event["messages"] || [], &message_row(run_id, conversation, role, &1))
    if rows != [], do: upsert_events(rows)
  end

  defp message_row(run_id, conversation, role, %{"id" => id, "type" => type} = message) do
    position = get_in(message, ["time", "created"])
    row(run_id, conversation, role, id, position, type, message)
  end

  defp row(run_id, conversation, role, entry, position, kind, payload) do
    %{
      run_id: run_id,
      conversation: conversation,
      role: role,
      entry: entry,
      position: position,
      kind: kind,
      payload: payload
    }
  end

  defp upsert_events(rows) do
    rows
    |> Enum.chunk_every(100)
    |> Enum.each(fn chunk ->
      result =
        Ash.bulk_create(chunk, Event, :create,
          batch_size: 100,
          transaction: false,
          return_records?: false,
          return_errors?: true,
          notify?: false,
          return_notifications?: false
        )

      if result.error_count > 0 do
        Logger.warning("dropping transcript events: #{inspect(result.errors)}")
      end
    end)
  rescue
    error -> Logger.warning("dropping transcript events: #{Exception.message(error)}")
  end

  ## Questions

  def list_questions(run_id) do
    Question
    |> Ash.Query.filter(run_id == ^run_id)
    # Times are kept to the second: the id keeps questions asked in the same second in the order they came.
    |> Ash.Query.sort([:inserted_at, :id])
    |> Ash.read!()
  end

  def get_question(run_id, qid) do
    Question |> Ash.Query.filter(run_id == ^run_id and qid == ^qid) |> Ash.read_one!()
  end

  @doc "Stores a question (a known one keeps its answer). `form` is the opencode form, or `nil`."
  def upsert_question(run_id, qid, text, form \\ nil) do
    # A question for a run Phoenix does not know is dropped.
    if Ash.get!(Run, run_id, not_found_error?: false) do
      Question
      |> Ash.Changeset.for_create(:create, %{run_id: run_id, qid: qid, text: text, form: form})
      |> persist(:create)
    else
      {:error, :unknown_run}
    end
  end

  def answer_question(%Question{} = question, answer) do
    question
    |> Ash.Changeset.for_update(:update, %{answer: answer, answered_at: DateTime.utc_now(:second)})
    |> persist(:update)
  end

  @doc """
  Takes over the runner's questions after a restart: adds missing ones, marks answered ones, and withdraws open
  questions the runner no longer has (a form that went with an opencode restart; the agent asks again).
  `asked_at` is when the runner was asked for `questions`: a question stored since then is not withdrawn.
  """
  def sync_questions(run_id, questions, asked_at \\ nil) do
    known = MapSet.new(questions, & &1.qid)

    for %{qid: qid, text: text, answered: answered} = q <- questions do
      {:ok, question} = upsert_question(run_id, qid, text, q[:form])

      if answered and is_nil(question.answered_at) do
        question
        |> Ash.Changeset.for_update(:update, %{answered_at: DateTime.utc_now(:second)})
        |> Ash.update!()
      end
    end

    # A question stored since the runner was asked (`asked_at`, to the second) may be one it opened after it
    # answered: it is kept.
    open =
      for %Question{answered_at: nil, qid: qid} = question <- list_questions(run_id),
          is_nil(asked_at) or DateTime.compare(question.inserted_at, asked_at) == :lt,
          do: qid

    withdraw_questions(run_id, Enum.reject(open, &MapSet.member?(known, &1)))
  end

  @doc "Withdraws the open questions of a run among `qids`; answered ones stay."
  def withdraw_questions(run_id, qids) do
    for %Question{answered_at: nil, qid: qid} = question <- list_questions(run_id),
        qid in qids,
        do: withdraw_question(question)

    :ok
  end

  @doc "Removes an open question the agent will not get an answer to (it asks again)."
  def withdraw_question(%Question{} = question), do: Ash.destroy!(question)
end
