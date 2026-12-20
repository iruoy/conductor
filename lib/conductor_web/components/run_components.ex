defmodule ConductorWeb.RunComponents do
  @moduledoc """
  Pieces shared by the run pages: the status chip, durations and times, and the transcript of a conversation.

  A conversation is an opencode session; its transcript is the session's messages (see `Conductor.Runs.Event`).
  `transcript/3` and `add_entry/4` turn them into the items the run page streams: what the agent was told, each
  answer of the agent with its text, reasoning and tool calls (a call carries its own result), how executions and
  compactions went, and Conductor's own notes. A turn runs from what the agent was told to the answer it stops with;
  once it has that answer, the answers that led up to it fold into one item of kind `work`.
  """

  @markdown_parse_ms 250
  @output_max 8000

  # The default sanitizer drops `<input>`, and with it the checkbox of a task list item. Raw HTML in the text is
  # already escaped, so the only input is a task list's, and it is always made a checkbox that cannot be toggled.
  @markdown_sanitize Keyword.merge(MDEx.Document.default_sanitize_options(),
                       add_tags: ["input"],
                       add_tag_attributes: %{"input" => ["checked"]},
                       set_tag_attribute_values: %{
                         "input" => %{"type" => "checkbox", "disabled" => ""}
                       }
                     )

  use Phoenix.Component
  import ConductorWeb.CoreComponents, only: [icon: 1]
  alias Conductor.OpenCode.Feed

  attr :status, :atom, required: true, doc: "a `Conductor.Runs.Run` status"
  attr :id, :string, default: nil

  @doc """
  The status of a run as a pill with a dot, in the colours of the status: under way (`provisioning`, `running`,
  `handing_off`) info, `waiting_for_input` warning, `completed` in review, `merged` success, `failed` error, anything else neutral.
  The label is the status in words; `data-status` carries the status itself.
  """
  def status_badge(assigns) do
    ~H"""
    <span
      id={@id}
      data-status={@status}
      class={[
        "badge h-5 gap-[5px] whitespace-nowrap border-0 px-[7px] align-middle text-[11px] font-medium",
        badge_class(@status)
      ]}
    >
      <span class="size-[5px] rounded-full bg-current"></span>{status_label(@status)}
    </span>
    """
  end

  @doc "A capitalized run status in words: `:waiting_for_input` is \"Waiting for input\"."
  def status_label(:running), do: "In progress"
  def status_label(:completed), do: "In review"
  def status_label(:merged), do: "Done"

  def status_label(status),
    do: status |> to_string() |> String.replace("_", " ") |> String.capitalize()

  defp badge_class(:completed), do: "bg-chip-info-bg text-primary"
  defp badge_class(:merged), do: "bg-chip-success-bg text-chip-success-fg"
  defp badge_class(:failed), do: "bg-chip-error-bg text-chip-error-fg"
  defp badge_class(:waiting_for_input), do: "bg-chip-warning-bg text-chip-warning-fg"

  defp badge_class(status) when status in ~w(running provisioning handing_off)a,
    do: "bg-chip-info-bg text-chip-info-fg"

  defp badge_class(_), do: "bg-muted text-fg-neutral"

  @doc """
  How long a run took, to the minute (`<1m`, `21m`, `1h 5m`): from when it was picked up to its last update once
  it is finished, to `now` while it is under way. A run that has not started (`picked_up`) has none: `—`.
  """
  def run_duration(run, now \\ DateTime.utc_now())
  def run_duration(%{status: :picked_up}, _now), do: "—"

  def run_duration(%{status: status} = run, now) do
    ended = if status in Conductor.Runs.Run.terminal_statuses(), do: run.updated_at, else: now
    minutes(DateTime.diff(ended, run.inserted_at, :second))
  end

  defp minutes(seconds) when seconds < 60, do: "<1m"
  defp minutes(seconds) when seconds < 3600, do: "#{div(seconds, 60)}m"
  defp minutes(seconds), do: "#{div(seconds, 3600)}h #{rem(div(seconds, 60), 60)}m"

  @doc """
  A point in time as the page shows it, in the server's timezone: the time (`14:02`), and the date before it when
  it is not today (`7 Oct 14:02`). Nothing for `nil`.
  """
  def local_time(nil), do: ""

  def local_time(%DateTime{} = at) do
    local =
      at
      |> DateTime.shift_zone!("Etc/UTC")
      |> DateTime.to_naive()
      |> NaiveDateTime.truncate(:second)
      |> NaiveDateTime.to_erl()
      |> :calendar.universal_time_to_local_time()
      |> NaiveDateTime.from_erl!()

    {today, _time} = :calendar.local_time()
    today? = NaiveDateTime.to_date(local) == Date.from_erl!(today)
    Calendar.strftime(local, if(today?, do: "%H:%M", else: "%-d %b %H:%M"))
  end

  @doc "A model reference (`%{\"providerID\", \"id\", \"variant\"}`) as `provider/model`."
  def model_id(%{"providerID" => provider, "id" => id}), do: "#{provider}/#{id}"
  def model_id(%{"id" => id}), do: id
  def model_id(_model), do: "Unknown model"

  # ─── Transcript ─────────────────────────────────────────────────────────

  @doc """
  The DOM id of a transcript entry: `ev-<conversation>-<entry>`, where the entry is the opencode message id (or
  the key of a Conductor note).
  """
  def item_id(conversation, entry),
    do: "ev-#{conversation}-#{String.replace(to_string(entry), ~r/[^A-Za-z0-9_-]/, "-")}"

  @doc """
  What a transcript remembers while it is shown, to take messages as they come: the conversation and its role,
  the first prompt (the issue for the head), the turn going on (its start and its answers so far), the entries it
  shows, and the answers that went into a fold.
  """
  def transcript_state(conversation, role) do
    %{
      conversation: conversation,
      role: role,
      first: nil,
      started: nil,
      turn: [],
      known: MapSet.new(),
      folded: MapSet.new()
    }
  end

  @doc """
  The items a conversation's stored events show, in order, and the transcript state after them (see
  `add_entry/4`).
  """
  def transcript(conversation, role, events) do
    # The items by id, and their ids newest first: an insert or delete is then not a walk through every item.
    {order, by_id, state} =
      Enum.reduce(events, {[], %{}, transcript_state(conversation, role)}, fn
        event, {order, by_id, state} ->
          case add_entry(state, event.entry, event.kind, event.payload) do
            {:ok, state, ops} ->
              {order, by_id} = Enum.reduce(ops, {order, by_id}, &apply_op/2)
              {order, by_id, state}

            # A stored transcript has each message once, so nothing it holds was folded before.
            :reload ->
              {order, by_id, state}
          end
      end)

    # An id inserted again after a delete went to the end, as it would have in a list: its latest place counts.
    items = order |> Enum.uniq() |> Enum.reverse() |> Enum.flat_map(&List.wrap(by_id[&1]))
    {items, state}
  end

  # An insert of a known id changes the item where it is; a new one (or one deleted before) goes at the end.
  defp apply_op({:insert, item}, {order, by_id}) do
    order = if Map.has_key?(by_id, item.id), do: order, else: [item.id | order]
    {order, Map.put(by_id, item.id, item)}
  end

  defp apply_op({:delete, id}, {order, by_id}), do: {order, Map.delete(by_id, id)}

  @doc """
  Takes one entry of the conversation, new or changed: `{:ok, state, ops}` with the stream operations that show
  it (`{:insert, item}` adds an item or changes it where it is, `{:delete, id}` takes one away), or `:reload` when
  it changes an answer that already went into a fold (the transcript is then best read again).
  """
  def add_entry(state, entry, kind, payload) do
    known? = MapSet.member?(state.known, entry)
    state = %{state | known: MapSet.put(state.known, entry)}

    cond do
      MapSet.member?(state.folded, entry) ->
        :reload

      kind == "assistant" and Enum.any?(state.turn, &(&1["id"] == entry)) ->
        turn = Enum.map(state.turn, &if(&1["id"] == entry, do: payload, else: &1))
        fold(%{state | turn: turn}, payload, [{:insert, assistant_item(state, payload)}])

      kind == "assistant" and known? ->
        {:ok, state, [{:insert, assistant_item(state, payload)}]}

      kind == "assistant" ->
        state = %{state | turn: state.turn ++ [payload]}
        fold(state, payload, [{:insert, assistant_item(state, payload)}])

      known? ->
        {:ok, state, List.wrap(other_item(state, entry, kind, payload)) |> inserts()}

      kind == "user" and blank?(payload["text"]) ->
        {:ok, state, []}

      kind == "user" ->
        first = state.first || entry
        item = other_item(%{state | first: first}, entry, kind, payload)

        {:ok, %{state | first: first, turn: [], started: get_in(payload, ["time", "created"])},
         [{:insert, item}]}

      kind == "idle" ->
        {:ok, %{state | turn: [], started: nil},
         inserts(List.wrap(other_item(state, entry, kind, payload)))}

      true ->
        {:ok, state, inserts(List.wrap(other_item(state, entry, kind, payload)))}
    end
  end

  defp inserts(items), do: Enum.map(items, &{:insert, &1})

  defp blank?(text), do: not is_binary(text) or String.trim(text) == ""

  # The answer that ends a turn folds the answers before it into one item, where the first of them was.
  defp fold(state, message, ops) do
    if final?(message) do
      work = Enum.reject(state.turn, &(&1["id"] == message["id"]))

      # A turn the agent started itself (as when its subagents wake it) starts with its first answer.
      started = state.started || (work != [] && get_in(hd(work), ["time", "created"]))
      state = %{state | turn: [], started: nil}

      case work do
        [] ->
          {:ok, state, ops}

        [first | rest] ->
          ended = get_in(message, ["time", "completed"]) || get_in(message, ["time", "created"])
          ms = if is_number(started) and is_number(ended), do: max(ended - started, 0)

          work_item = %{
            id: item_id(state.conversation, first["id"]),
            kind: "work",
            messages: work,
            ms: ms
          }

          folded = Enum.reduce(work, state.folded, &MapSet.put(&2, &1["id"]))

          {:ok, %{state | folded: folded},
           Enum.map(rest, &{:delete, item_id(state.conversation, &1["id"])}) ++
             [{:insert, work_item} | ops]}
      end
    else
      {:ok, state, ops}
    end
  end

  @doc """
  Whether an answer ends its turn: it stopped (not to call tools, not on an error) with text, and none of its
  calls is still going.
  """
  def final?(%{"type" => "assistant", "finish" => "stop"} = message) do
    content = message["content"] || []

    is_nil(message["error"]) and
      Enum.any?(content, &(&1["type"] == "text" and not blank?(&1["text"]))) and
      not Enum.any?(content, &running_call?/1)
  end

  def final?(_message), do: false

  defp running_call?(%{"type" => "tool", "state" => %{"status" => status}}),
    do: status in ["streaming", "running", "pending"]

  defp running_call?(_part), do: false

  defp assistant_item(state, message),
    do: %{
      id: item_id(state.conversation, message["id"]),
      kind: "assistant",
      message: message,
      output: %{}
    }

  defp other_item(state, entry, "user", payload) do
    from =
      cond do
        state.role != "head" -> "head"
        String.starts_with?(entry, ["msg_conflict", "msg_review"]) -> "conductor"
        state.first == entry -> "issue"
        true -> "you"
      end

    if blank?(payload["text"]),
      do: nil,
      else: %{
        id: item_id(state.conversation, entry),
        kind: "user",
        text: payload["text"],
        from: from
      }
  end

  defp other_item(state, entry, "idle", %{"outcome" => outcome} = payload)
       when outcome in ["failed", "interrupted"],
       do: %{id: item_id(state.conversation, entry), kind: "idle", message: payload}

  defp other_item(state, entry, kind, payload)
       when kind in ["compaction", "conductor.note"],
       do: %{id: item_id(state.conversation, entry), kind: kind, message: payload}

  defp other_item(state, entry, "synthetic", %{"text" => text} = message) when is_binary(text) do
    synthetic_item(item_id(state.conversation, entry), text, message)
  end

  defp other_item(_state, _entry, _kind, _payload), do: nil

  # OpenCode wraps the Markdown it sends back to the parent agent. Only unwrap
  # synthetic messages, so examples in chat and command output stay literal.
  @background_result ~r/\A<background-result(?:\s+[\w:-]+="[^"]*")*\s*>(.*)<\/background-result>\z/s
  defp synthetic_item(id, text, message) do
    text =
      String.replace(
        text,
        ~r/\A\s*<background-result-count>\s*\d+\s*<\/background-result-count>\s*/,
        ""
      )

    case Regex.run(@background_result, String.trim(text), capture: :all_but_first) do
      [body] ->
        %{
          id: id,
          kind: "background-result",
          title: message["description"] || "Background result",
          state: get_in(message, ["metadata", "state"]),
          text: body
        }

      nil ->
        unless blank?(text), do: %{id: id, kind: "synthetic", text: text}
    end
  end

  @doc "The ids of the tool calls of an answer."
  def call_ids(%{"content" => content}) when is_list(content),
    do: for(%{"type" => "tool", "id" => id} <- content, do: id)

  def call_ids(_message), do: []

  @doc "Whether an answer has a tool call that is still going."
  def running?(%{"content" => content}) when is_list(content),
    do: Enum.any?(content, &running_call?/1)

  def running?(_message), do: false

  @doc "Whether an answer already shows a part of this type (`text` or `reasoning`) with something in it."
  def has_part?(%{"content" => content}, type) when is_list(content),
    do: Enum.any?(content, &(&1["type"] == type and not blank?(&1["text"])))

  def has_part?(_message, _type), do: false

  # ─── Scroller ───────────────────────────────────────────────────────────

  attr :id, :string, required: true

  attr :key, :any,
    default: nil,
    doc: "what is shown; when it changes the scroller goes back to the end"

  attr :class, :any, default: nil
  slot :inner_block, required: true

  @doc """
  The scrolling frame of a transcript. It opens at the end and follows what comes in for as long as the reader
  stays there; scrolling away lets go, and the button or scrolling back to the end picks it up again.
  """
  def message_scroller(assigns) do
    ~H"""
    <div id={@id} phx-hook=".MessageScroller" data-scroller-key={@key} class={["relative", @class]}>
      <div
        data-scroller-viewport
        role="region"
        aria-label="Messages"
        tabindex="0"
        class="h-full overflow-y-auto overscroll-contain outline-none"
      >
        <div
          data-scroller-content
          role="log"
          aria-relevant="additions"
          class="mx-auto max-w-5xl space-y-4 px-4 py-4 sm:px-6"
        >
          {render_slot(@inner_block)}
        </div>
      </div>
      <button
        type="button"
        data-scroller-button
        data-active="false"
        inert
        tabindex="-1"
        aria-label="Jump to latest"
        class="btn btn-circle btn-sm absolute bottom-3 left-1/2 -translate-x-1/2 shadow-md transition duration-200 data-[active=false]:pointer-events-none data-[active=false]:translate-y-2 data-[active=false]:opacity-0"
      >
        <.icon name="hero-arrow-down-micro" class="size-4" />
      </button>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".MessageScroller">
      // How close to the end, in pixels, still counts as being there.
      const EDGE = 8

      export default {
        mounted() {
          this.viewport = this.el.querySelector("[data-scroller-viewport]")
          this.content = this.el.querySelector("[data-scroller-content]")
          this.button = this.el.querySelector("[data-scroller-button]")
          this.key = this.el.dataset.scrollerKey
          this.following = true
          // A smooth scroll to the end passes positions that are not the end; those must not let go.
          this.jumping = false

          this.viewport.addEventListener("scroll", () => {
            if (this.atEnd()) {
              this.following = true
              this.jumping = false
            } else if (!this.jumping) {
              this.following = false
            }
            this.sync()
          }, {passive: true})

          // The reader taking over ends a jump, so that the scroll that follows lets go.
          for (const type of ["wheel", "touchstart", "pointerdown", "keydown"]) {
            this.viewport.addEventListener(type, () => this.jumping = false, {passive: true})
          }

          this.button.addEventListener("click", () => {
            const still = window.matchMedia("(prefers-reduced-motion: reduce)").matches
            this.following = true
            this.jumping = !still
            this.viewport.scrollTo({top: this.viewport.scrollHeight, behavior: still ? "auto" : "smooth"})
            this.viewport.focus({preventScroll: true})
          })

          // Streaming text, a fold opening and the frame itself resizing all move the end.
          this.observer = new ResizeObserver(() => this.follow())
          this.observer.observe(this.content)
          this.observer.observe(this.viewport)
          this.follow()
        },

        updated() {
          if (this.el.dataset.scrollerKey !== this.key) {
            this.key = this.el.dataset.scrollerKey
            this.following = true
          }
          this.follow()
        },

        destroyed() {
          this.observer.disconnect()
        },

        atEnd() {
          const {scrollHeight, scrollTop, clientHeight} = this.viewport
          return scrollHeight - scrollTop - clientHeight <= EDGE
        },

        follow() {
          if (this.following) {
            this.jumping = false
            this.viewport.scrollTop = this.viewport.scrollHeight
          }
          this.sync()
        },

        // A patch puts the button back as the server rendered it, so this runs after each one too.
        sync() {
          const active = !this.atEnd()
          this.button.dataset.active = String(active)
          this.button.inert = !active
        }
      }
    </script>
    """
  end

  # ─── Messages ───────────────────────────────────────────────────────────

  attr :from, :string, required: true, values: ~w(agent issue you head conductor)
  attr :text, :string, required: true

  @doc """
  A message of the conversation: a square badge, who it is from, and the text. What the agent says is the agent's
  (`agent`); what it was told is the issue (`issue`, the head's first prompt), you (`you`, later prompts), or the
  head agent (`head`, what a subagent is told).
  """
  def chat_message(assigns) do
    assigns =
      assign(assigns,
        who:
          case assigns.from do
            "agent" -> %{badge: "AG", label: "Agent", color: "bg-info text-info-content"}
            "issue" -> %{badge: "IS", label: "Issue", color: "bg-muted text-fg-neutral"}
            "head" -> %{badge: "HD", label: "Head agent", color: "bg-muted text-fg-neutral"}
            "conductor" -> %{badge: "CO", label: "Conductor", color: "bg-muted text-fg-neutral"}
            _ -> %{badge: "YOU", label: "You", color: "bg-muted text-fg-neutral"}
          end
      )

    ~H"""
    <article data-from={@from} class="flex gap-2">
      <div
        data-badge
        aria-hidden="true"
        class={[
          "flex size-6 shrink-0 items-center justify-center rounded-field text-[10px] font-semibold",
          String.length(@who.badge) > 2 && "tracking-tighter",
          @who.color
        ]}
      >
        {@who.badge}
      </div>
      <div class="min-w-0 flex-1 pt-px">
        <div data-label class="mb-px text-[11px] text-fg-secondary">{@who.label}</div>
        <div class="prose prose-sm max-w-none text-sm leading-normal text-base-content [overflow-wrap:anywhere]">
          {markdown(@text)}
        </div>
      </div>
    </article>
    """
  end

  attr :id, :string, default: nil
  attr :text, :string, required: true

  attr :suffix, :string,
    default: nil,
    doc: "secondary text after the label, as the command of a tool call"

  attr :note, :any, default: nil, doc: "a remark after the label, as how much of it failed"
  attr :meta, :string, default: nil, doc: "what stands at the far end, as how long it took"
  attr :streaming, :boolean, default: false, doc: "still going on: a dot pulses before the label"
  slot :inner_block, required: true

  # A line of the transcript for what the agent did besides talking: a chevron, what it was, and how long it took at
  # the far end. It opens to show what is inside.
  defp row(assigns) do
    ~H"""
    <details id={@id} class="rounded-field border border-base-300 bg-base-100">
      <summary class={[
        "flex h-[26px] min-w-0 cursor-pointer list-none items-center gap-1.5 rounded-field px-2 text-xs",
        "text-fg-secondary transition-colors hover:text-base-content [&::-webkit-details-marker]:hidden"
      ]}>
        <.icon
          name="hero-chevron-right-micro"
          class="size-3 shrink-0 transition-transform duration-150 [details[open]>summary>&]:rotate-90 motion-reduce:transition-none"
        />
        <.pulse_dot :if={@streaming} class="size-1.5 bg-dot-blue" />
        <span class="truncate">
          <span data-row-text>{@text}</span>
          <span :if={@suffix not in [nil, ""]} class="ms-1 font-mono text-[11.5px]">{@suffix}</span>
          <span :if={@note not in [nil, false, ""]} data-row-note class="text-chip-error-fg">
            · {@note}
          </span>
        </span>
        <span class="flex-1"></span>
        <span :if={@meta} data-row-meta class="shrink-0 tabular-nums text-fg-tertiary">{@meta}</span>
      </summary>
      <div class="border-t border-base-300 p-2">{render_slot(@inner_block)}</div>
    </details>
    """
  end

  attr :class, :any, default: nil
  attr :pulse, :boolean, default: true

  # A dot that pulses for what is going on now; it stays still for a reader who asked for less motion.
  def pulse_dot(assigns) do
    ~H"""
    <span
      data-pulse={@pulse}
      class={["shrink-0 rounded-full", @pulse && "motion-safe:animate-dot-pulse", @class]}
    ></span>
    """
  end

  attr :id, :string, default: nil
  attr :text, :string, required: true
  attr :streaming, :boolean, default: false

  @doc """
  The agent's reasoning. While it streams in, it shows as it comes, after a pulsing dot; once that is over it is a
  line that opens.
  """
  def reasoning(%{streaming: true} = assigns) do
    ~H"""
    <div
      id={@id}
      data-thinking
      class="flex items-start gap-2 rounded-field border border-dashed border-line-strong px-2 py-1.5 text-xs text-fg-secondary"
    >
      <.pulse_dot class="mt-1 size-1.5 bg-dot-blue" />
      <div class="min-w-0 flex-1">
        <span class="font-medium text-base-content">Thinking</span>
        <div class="prose prose-sm max-h-52 max-w-none overflow-y-auto text-xs italic leading-[1.45] text-fg-secondary">
          {markdown(@text)}
        </div>
      </div>
    </div>
    """
  end

  def reasoning(assigns) do
    ~H"""
    <.row id={@id} text="Thought">
      <div class="prose prose-sm max-h-52 max-w-none overflow-y-auto text-xs leading-[1.45] text-fg-secondary">
        {markdown(@text)}
      </div>
    </.row>
    """
  end

  # ─── Tools ──────────────────────────────────────────────────────────────

  attr :id, :string, default: nil
  attr :name, :string, required: true
  attr :args, :any, default: nil

  attr :output, :string,
    default: "",
    doc: "what the tool has put out so far or, once it is done, its result"

  attr :diff, :string, default: nil, doc: "what an edit changed, shown instead of its result"
  attr :streaming, :boolean, default: false, doc: "the tool is still running"
  attr :done, :boolean, default: false, doc: "the tool has answered"
  attr :error, :boolean, default: false

  attr :duration_ms, :any, default: nil, doc: "from the tool's start to its result"

  attr :exit_code, :integer,
    default: nil,
    doc: "what a shell command that has ended exited with"

  attr :background, :boolean,
    default: false,
    doc: "whether the command or subagent continued in the background"

  attr :body, :boolean, default: true, doc: "whether the inner block has something to show"
  slot :inner_block, doc: "what the tool shows besides its output, as the list of a todo update"

  @doc """
  A tool call, as a box. Its header says what is called on what, and at the far end how it went: `running`, the
  exit code of a command, `done` or `failed`. Under it is what came out: the output, the diff of an edit, the
  content of a file that was written.
  """
  def tool(assigns) do
    call = tool_call(assigns.name, assigns.args)

    assigns =
      assign(assigns,
        call: call,
        # The header has one line; a call that takes more is shown whole under it.
        line: call |> String.split("\n", parts: 2) |> hd(),
        written: assigns.name == "write" && is_map(assigns.args) && assigns.args["content"],
        diff: if(assigns.error, do: nil, else: assigns.diff),
        status: tool_status(assigns)
      )

    ~H"""
    <div
      id={@id}
      data-tool={@name}
      class={[
        "overflow-hidden rounded-field border bg-base-100",
        if(@error, do: "border-chip-error-line", else: "border-base-300")
      ]}
    >
      <div class="flex h-[26px] min-w-0 items-center gap-1.5 px-2 text-xs">
        <.icon name={tool_icon(@name)} class="size-3 shrink-0 text-fg-secondary" />
        <span data-tool-name class="shrink-0 font-mono">{tool_label(@name)}</span>
        <span
          :if={@line != ""}
          data-tool-call
          title={@call}
          class="truncate font-mono text-fg-secondary"
        >
          {@line}
        </span>
        <span class="flex-1"></span>
        <span
          :if={valid_duration?(@duration_ms)}
          id={@id && "#{@id}-duration"}
          data-tool-duration
          title="Time from the tool's start to its result"
          class="shrink-0 tabular-nums text-fg-secondary"
        >
          {execution_duration(@duration_ms)}
        </span>
        <span
          :if={@status}
          data-tool-status={@status.state}
          class={[
            "inline-flex shrink-0 items-center gap-[5px] text-[11px] font-medium",
            @status.color
          ]}
        >
          <.pulse_dot pulse={@status.state == "running"} class="size-[5px] bg-current" />{@status.text}
        </span>
      </div>
      <%!-- Each pre is kept on one line: inside a pre, the line breaks of the template would show. --%>
      <pre
        :if={@line != @call}
        tabindex="0"
        role="group"
        aria-label={"#{@name} tool call"}
        class={[tool_pre(), wrap()]}
      >{@call}</pre>
      <div :if={@body and @inner_block != []} class="border-t border-muted px-2 py-1.5 text-xs">
        {render_slot(@inner_block)}
      </div>
      <pre
        :if={@written}
        tabindex="0"
        role="group"
        aria-label="Written file content"
        class={[tool_pre(), wrap(), "tool-code"]}
      >{ConductorWeb.CodeHighlight.render(truncate(@written, 8000), @args["path"])}</pre>
      <pre
        :if={@diff}
        tabindex="0"
        role="group"
        aria-label={"#{@name} diff"}
        data-diff
        class={[tool_pre(), "tool-code"]}
      >{ConductorWeb.CodeHighlight.diff(@diff)}</pre>
      <pre
        :if={@output != "" and !@diff}
        tabindex="0"
        role="group"
        aria-label={"#{@name} output"}
        id={@id && "#{@id}-output"}
        data-tool-output
        phx-hook={@id && "ToolOutputScroller"}
        class={[tool_pre(), wrap()]}
      >{@output}</pre>
    </div>
    """
  end

  # What a tool put out: Plex Mono at 11.5px, scrolling in its own box.
  defp tool_pre,
    do:
      "scrollable-output m-0 max-h-60 overflow-auto border-t border-muted bg-surface-2 px-2 py-1.5 font-mono text-[11.5px] leading-[1.45] text-fg-pre"

  defp wrap, do: "whitespace-pre-wrap break-all"

  defp tool_status(%{streaming: true}),
    do: %{state: "running", text: "running", color: "text-chip-info-fg"}

  defp tool_status(%{background: true}),
    do: %{state: "background", text: "background", color: "text-chip-info-fg"}

  defp tool_status(%{exit_code: 0}),
    do: %{state: "ok", text: "exit 0", color: "text-chip-success-fg"}

  defp tool_status(%{exit_code: code}) when is_integer(code),
    do: %{state: "error", text: "exit #{code}", color: "text-chip-error-fg"}

  defp tool_status(%{error: true}),
    do: %{state: "error", text: "failed", color: "text-chip-error-fg"}

  defp tool_status(%{done: true}), do: %{state: "ok", text: "done", color: "text-chip-success-fg"}
  defp tool_status(_assigns), do: nil

  defp tool_icon("shell"), do: "hero-command-line-micro"
  defp tool_icon("read"), do: "hero-document-text-micro"
  defp tool_icon(name) when name in ~w(glob grep), do: "hero-magnifying-glass-micro"
  defp tool_icon(name) when name in ~w(edit write), do: "hero-pencil-square-micro"
  defp tool_icon("subagent"), do: "hero-user-group-micro"
  defp tool_icon("question"), do: "hero-chat-bubble-left-ellipsis-micro"
  defp tool_icon("todowrite"), do: "hero-list-bullet-micro"
  defp tool_icon("webfetch"), do: "hero-globe-alt-micro"
  defp tool_icon("conductor_set_issue_status"), do: "hero-flag-micro"
  defp tool_icon(_name), do: "hero-wrench-screwdriver-micro"

  defp tool_label("conductor_set_issue_status"), do: "issue status"
  defp tool_label("todowrite"), do: "todos"
  defp tool_label(name), do: name

  @doc "What a tool is called on, in one line: the command, the file and the lines read from it, and so on."
  def tool_call("read", %{"path" => path} = args) do
    case {args["offset"], args["limit"]} do
      {nil, nil} -> path
      {offset, nil} -> "#{path}:#{offset}-"
      {offset, limit} -> "#{path}:#{offset || 1}-#{(offset || 1) + limit - 1}"
    end
  end

  def tool_call(name, %{"pattern" => pattern} = args) when name in ~w(glob grep) do
    where = args["path"] || args["include"]
    if where, do: "#{pattern} in #{where}", else: pattern
  end

  def tool_call("conductor_set_issue_status", %{"number" => number, "status" => status}),
    do: "##{number} → #{status}"

  def tool_call("subagent", args) when is_map(args) do
    [args["agent"], args["description"]] |> Enum.reject(&blank?/1) |> Enum.join(": ")
  end

  def tool_call("todowrite", %{"todos" => todos}) when is_list(todos),
    do: count(length(todos), "item")

  def tool_call("question", %{"questions" => [%{"question" => question} | _]}), do: question
  def tool_call(_name, %{"command" => command}) when is_binary(command), do: command
  def tool_call(_name, %{"path" => path}) when is_binary(path), do: path
  def tool_call(_name, %{"url" => url}) when is_binary(url), do: url
  def tool_call(_name, args) when is_map(args) and args != %{}, do: JSON.encode!(args)
  def tool_call(_name, _args), do: ""

  attr :part, :map,
    required: true,
    doc: "a `tool` part of an answer: `id`, `name`, `state`, `time`"

  attr :output, :string, default: nil, doc: "what a running shell command has put out so far"

  @doc "A tool call of an answer, with its result: the box of `tool/1`, as each tool is best shown."
  def tool_part(assigns) do
    %{"name" => name} = part = assigns.part
    state = part["state"] || %{}
    status = state["status"]
    args = if is_map(state["input"]), do: state["input"], else: %{}
    result = Conductor.Text.printable(Feed.text(state["content"]))
    error = get_in(state, ["error", "message"])
    shell = if name == "shell" and status == "completed", do: shell_result(state)

    # A background launch returns instructions for the parent agent. The
    # subagent's actual result comes in a separate synthetic message.
    launched? =
      name == "subagent" and status == "completed" and
        get_in(state, ["metadata", "status"]) == "running"

    output =
      if status in ["streaming", "running", "pending"] do
        assigns.output |> Conductor.Text.printable() |> tail_text(@output_max)
      else
        text =
          if error, do: Enum.join(Enum.reject([result, error], &blank?/1), "\n"), else: result

        tool_output(name, text)
      end

    assigns =
      assign(assigns,
        name: name,
        args: args,
        output: output,
        diff: if(name == "edit" and status == "completed", do: edit_diff(args)),
        streaming: status in ["streaming", "running", "pending"],
        done: status == "completed",
        error: status == "error" or shell_failed?(shell),
        exit_code: if(is_integer(shell), do: shell),
        background: shell == :background or launched?,
        duration: tool_duration(part["time"]),
        todos: if(name == "todowrite", do: List.wrap(args["todos"]))
      )

    assigns = assign(assigns, body?: assigns.todos not in [nil, []] or name == "subagent")

    ~H"""
    <.tool
      id={"tool-#{@part["id"]}"}
      name={@name}
      args={@args}
      output={if(@name in ["todowrite", "subagent"] and @done, do: "", else: @output)}
      diff={@diff}
      streaming={@streaming}
      done={@done}
      error={@error}
      exit_code={@exit_code}
      background={@background}
      duration_ms={@duration}
      body={@body?}
    >
      <ul :if={@todos not in [nil, []]} data-todos class="space-y-0.5">
        <li :for={todo <- @todos} data-todo={todo["status"]} class="flex items-start gap-1.5">
          <.icon
            name={todo_icon(todo["status"])}
            class={["mt-px size-3.5 shrink-0", todo_color(todo["status"])]}
          />
          <span class={[todo["status"] == "completed" && "text-fg-secondary line-through"]}>
            {todo["content"]}
          </span>
        </li>
      </ul>
      <div :if={@name == "subagent"} data-subagent class="space-y-1">
        <div
          :if={@args["prompt"]}
          class="max-h-40 overflow-y-auto whitespace-pre-wrap text-fg-secondary"
        >
          {@args["prompt"]}
        </div>
        <div
          :if={@done and !@background and @output != ""}
          class="prose prose-sm max-w-none border-t border-muted pt-1 text-xs"
        >
          {markdown(@output)}
        </div>
      </div>
    </.tool>
    """
  end

  defp todo_icon("completed"), do: "hero-check-circle-micro"
  defp todo_icon("in_progress"), do: "hero-arrow-path-micro"
  defp todo_icon("cancelled"), do: "hero-x-circle-micro"
  defp todo_icon(_status), do: "hero-stop-circle-micro"

  defp todo_color("completed"), do: "text-chip-success-fg"
  defp todo_color("in_progress"), do: "text-chip-info-fg"
  defp todo_color(_status), do: "text-fg-tertiary"

  # Keep the command's last lines (often the failure or test summary) as well as its first lines.
  defp tool_output("shell", text) when byte_size(text) > @output_max do
    half = div(@output_max, 2)

    Conductor.Text.first_bytes(text, half) <>
      "\n… (truncated)\n" <> Conductor.Text.last_bytes(text, half)
  end

  defp tool_output(_name, text), do: truncate(text, @output_max)

  # OpenCode can complete the tool call while its command continues in the background.
  defp shell_result(state) do
    meta = state["metadata"] || %{}

    cond do
      meta["status"] == "running" ->
        :background

      meta["timeout"] || meta["killed"] || meta["signal"] ->
        :failed

      is_integer(meta["exit"]) ->
        meta["exit"]

      true ->
        case Regex.run(~r/(?:\A|\n)Exit code: (-?\d+)\s*\z/, Feed.text(state["content"])) do
          [_, code] -> String.to_integer(code)
          nil -> nil
        end
    end
  end

  defp shell_failed?(result), do: result == :failed or (is_integer(result) and result != 0)

  @doc "What an edit changed, as a diff of the text it replaced and the text it put in its place."
  def edit_diff(%{"oldString" => old, "newString" => new} = args)
      when is_binary(old) and is_binary(new) do
    lines =
      String.split(old, "\n")
      |> List.myers_difference(String.split(new, "\n"))
      |> Enum.flat_map(fn
        {:eq, lines} -> Enum.map(lines, &(" " <> &1))
        {:del, lines} -> Enum.map(lines, &("-" <> &1))
        {:ins, lines} -> Enum.map(lines, &("+" <> &1))
      end)

    header = if args["path"], do: ["--- #{args["path"]}", "+++ #{args["path"]}"], else: []
    truncate(Enum.join(header ++ lines, "\n"), @output_max)
  end

  def edit_diff(_args), do: nil

  defp tool_duration(%{"completed" => completed} = time) when is_number(completed) do
    start = time["ran"] || time["created"]
    if is_number(start), do: max(completed - start, 0)
  end

  defp tool_duration(_time), do: nil

  # ─── Prompt ─────────────────────────────────────────────────────────────

  attr :id, :string, required: true
  attr :placeholder, :string, default: nil

  attr :label, :string,
    default: nil,
    doc: "the label of the field when no header is one; it is not shown"

  attr :submit, :string, default: "Send", doc: "what the submit button says"
  attr :accent, :boolean, default: false, doc: "the submit button stands out, as for a question"
  attr :hint, :string, default: nil, doc: "a line under the field"
  attr :optional, :boolean, default: false, doc: "the form may be sent with an empty field"

  attr :disabled, :boolean,
    default: false,
    doc: "there is nothing to say now, as before the agent starts"

  attr :on_stop, :any, default: nil, doc: "what the stop button does; without it there is none"

  attr :rest, :global, include: ~w(phx-submit)

  slot :header,
    doc: "what the prompt is for, as the question it answers; its label points at the field"

  slot :inner_block, doc: "hidden fields to send along"

  @doc """
  The prompt under a transcript, a bar across the page: a field that grows with what is typed, sent with Enter
  (Shift+Enter starts a new line; Escape leaves the field). While the agent works there is a button to stop it as well.
  """
  def chat_prompt(assigns) do
    ~H"""
    <form id={@id} phx-hook=".ChatPrompt" class="flex w-full flex-col gap-1.5" {@rest}>
      <div :if={@header != []} data-prompt-header>
        {render_slot(@header)}
      </div>
      {render_slot(@inner_block)}
      <div class="flex items-end gap-1.5">
        <label :if={@label} for={"#{@id}-text"} class="sr-only">{@label}</label>
        <textarea
          id={"#{@id}-text"}
          name="text"
          rows="1"
          required={!@optional}
          disabled={@disabled}
          placeholder={@placeholder}
          class="max-h-48 min-h-7 min-w-0 flex-1 resize-none rounded border border-line-strong bg-base-100 px-2 py-1 text-[13px] leading-[18px] text-base-content outline-none transition-colors placeholder:text-fg-tertiary focus:border-primary disabled:cursor-not-allowed disabled:opacity-60"
        ></textarea>
        <button
          :if={@on_stop}
          type="button"
          id={"#{@id}-stop"}
          phx-click={@on_stop}
          aria-label="Stop"
          class="btn btn-sm h-7 min-h-0 border-line-strong bg-base-100 px-2"
        >
          <.icon name="hero-stop-micro" class="size-4" />
        </button>
        <button
          :if={!@disabled or !@on_stop}
          type="submit"
          id={"#{@id}-submit"}
          disabled={@disabled}
          class={[
            "btn btn-sm h-7 min-h-0 px-3 text-xs font-medium",
            if(@accent, do: "btn-primary", else: "border-line-strong bg-base-100")
          ]}
        >
          {@submit}
        </button>
      </div>
      <p :if={@hint} id={"#{@id}-hint"} class="text-[11px] text-fg-secondary">{@hint}</p>
    </form>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".ChatPrompt">
      export default {
        mounted() {
          this.text = this.el.querySelector("textarea")

          this.text.addEventListener("keydown", (event) => {
            if (event.key === "Escape") {
              this.text.blur()
            } else if (event.key === "Enter" && !event.shiftKey && !event.isComposing) {
              event.preventDefault()
              this.el.requestSubmit()
            }
          })

          this.text.addEventListener("input", () => this.resize())
          this.resize()

          // What was typed has been sent; the form itself stays, so the text has to be taken out.
          this.handleEvent("prompt:sent", ({id}) => {
            if (id === this.el.id) {
              this.text.value = ""
              this.resize()
            }
          })
        },

        // Opening Details blurs the field, so LiveView may patch away an unsent draft.
        beforeUpdate() {
          this.draft = this.text.value
        },

        updated() {
          if (this.text.value !== this.draft) this.text.value = this.draft
          this.resize()
        },

        resize() {
          this.text.style.height = "auto"
          // The height counts the border, which the scroll height leaves out.
          const border = this.text.offsetHeight - this.text.clientHeight
          this.text.style.height = `${this.text.scrollHeight + border}px`
        }
      }
    </script>
    """
  end

  # ─── Transcript items ───────────────────────────────────────────────────

  attr :item, :map, required: true

  @doc "One item of a transcript, as `transcript/3` and `add_entry/4` make them."
  def transcript_item(%{item: %{kind: "user", from: "issue"}} = assigns) do
    {issue, instructions} = split_issue_prompt(assigns.item.text)
    assigns = assign(assigns, issue: issue, instructions: instructions)

    ~H"""
    <.chat_message from="issue" text={@issue} />
    <div :if={@instructions} class="mt-2">
      <.row id={"#{@item.id}-instructions"} text="Agent instructions">
        <div class="prose prose-sm max-w-none text-xs text-fg-secondary">
          {markdown(@instructions)}
        </div>
      </.row>
    </div>
    """
  end

  def transcript_item(%{item: %{kind: "user"}} = assigns) do
    ~H"""
    <.chat_message from={@item.from} text={@item.text} />
    """
  end

  def transcript_item(%{item: %{kind: "assistant"}} = assigns) do
    ~H"""
    <.answer id={@item.id} message={@item.message} output={@item[:output] || %{}} />
    """
  end

  # The answers that led up to the turn's last one: one closed line that says what was done in them.
  def transcript_item(%{item: %{kind: "work"}} = assigns) do
    calls = Enum.flat_map(assigns.item.messages, &tool_parts/1)
    thought? = Enum.any?(assigns.item.messages, &has_part?(&1, "reasoning"))
    assigns = assign(assigns, text: summary(thought?, calls), note: failed(calls))

    ~H"""
    <.row text={@text} note={@note} meta={@item.ms && duration(@item.ms)}>
      <div data-work class="space-y-1.5">
        <.answer
          :for={message <- @item.messages}
          id={item_id("w", message["id"])}
          message={message}
          output={%{}}
        />
      </div>
    </.row>
    """
  end

  def transcript_item(%{item: %{kind: "idle"}} = assigns) do
    ~H"""
    <div
      data-idle={@item.message["outcome"]}
      class={[
        "divider m-0 h-auto gap-2 text-[11px] before:h-px before:bg-base-300 after:h-px after:bg-base-300",
        if(@item.message["outcome"] == "failed",
          do: "text-chip-error-fg",
          else: "text-fg-tertiary"
        )
      ]}
    >
      <span class="min-w-0 truncate" title={get_in(@item.message, ["error", "message"])}>
        {idle_text(@item.message)}
      </span>
    </div>
    """
  end

  def transcript_item(%{item: %{kind: "compaction"}} = assigns) do
    ~H"""
    <div data-compaction={@item.message["status"]}>
      <.rule
        :if={@item.message["status"] != "completed" or blank?(@item.message["summary"])}
        text={compaction_text(@item.message)}
      />
      <details :if={@item.message["status"] == "completed" and !blank?(@item.message["summary"])}>
        <summary class="cursor-pointer list-none rounded-field transition-colors hover:text-base-content [&::-webkit-details-marker]:hidden">
          <.rule text={compaction_text(@item.message)} />
        </summary>
        <div class="prose prose-sm mt-1.5 max-h-96 max-w-none overflow-y-auto rounded-field border border-base-300 p-2 text-xs text-fg-secondary">
          {markdown(@item.message["summary"])}
        </div>
      </details>
    </div>
    """
  end

  def transcript_item(%{item: %{kind: "background-result"}} = assigns) do
    ~H"""
    <.row
      id={"#{@item.id}-result"}
      text={@item.title}
      meta={if @item.state == "completed", do: "Completed"}
      note={if @item.state in ["failed", "error", "cancelled"], do: String.capitalize(@item.state)}
    >
      <div class="prose prose-sm max-w-none text-xs leading-[1.45] text-fg-secondary">
        {markdown(@item.text)}
      </div>
    </.row>
    """
  end

  def transcript_item(%{item: %{kind: "synthetic"}} = assigns) do
    ~H"""
    <div
      data-synthetic
      class="prose prose-sm max-w-none ps-8 text-xs italic leading-[1.45] text-fg-tertiary"
    >
      {markdown(@item.text)}
    </div>
    """
  end

  # Setup output is a log in the details panel. Keep its summary visible when closed.
  def transcript_item(%{item: %{kind: "conductor.note"}} = assigns) do
    output = Conductor.Text.printable(assigns.item.message["text"])
    assigns = assign(assigns, output: unless(blank?(output), do: tool_output("shell", output)))

    ~H"""
    <.rule :if={!@output} text={@item.message["title"]} />
    <details :if={@output} data-note class="group open:pb-4">
      <summary class="flex cursor-pointer list-none items-center gap-2 py-4 font-semibold transition-colors hover:text-link [&::-webkit-details-marker]:hidden">
        <span data-rule>{@item.message["title"]}</span>
        <.icon
          name="hero-chevron-down-micro"
          class="ml-auto size-4 motion-safe:transition-transform group-open:rotate-180"
        />
      </summary>
      <pre
        tabindex="0"
        role="group"
        aria-label={@item.message["title"]}
        class={[
          tool_pre(),
          "max-h-80! whitespace-pre-wrap rounded-field border border-base-300! [overflow-wrap:anywhere]"
        ]}
      >{@output}</pre>
    </details>
    """
  end

  def transcript_item(assigns) do
    ~H"""
    <div class="text-[11px] text-fg-tertiary">{@item.kind}</div>
    """
  end

  # Only fold the instructions appended by Conductor.Prompt. An issue may have
  # its own heading with the same name.
  defp split_issue_prompt(text) do
    marker = ~r/\n## How to work\n\n(?=- You are in a git working tree of )/

    case String.split(text, marker, parts: 2) do
      [issue, instructions] -> {issue, instructions}
      _ -> {text, nil}
    end
  end

  attr :id, :string, required: true
  attr :message, :map, required: true
  attr :output, :map, default: %{}, doc: "what running shell commands put out, by call id"

  # An answer of the agent: which model gave it and how long it took, then its parts in order (text, reasoning,
  # tool calls with their results), and how it went wrong if it did.
  defp answer(assigns) do
    message = assigns.message
    created = get_in(message, ["time", "created"])
    completed = get_in(message, ["time", "completed"])

    assigns =
      assign(assigns,
        ms: if(is_number(created) and is_number(completed), do: max(completed - created, 0)),
        model: Conductor.Runs.message_model(message),
        parts: Enum.with_index(message["content"] || []),
        notice: answer_notice(message)
      )

    ~H"""
    <section data-model-response class="space-y-1.5">
      <header
        :if={@ms}
        id={"#{@id}-timing"}
        data-model-duration
        title="Model response time (not tool execution time)"
        class="px-1 py-1 text-[11px] tabular-nums text-fg-tertiary"
      >
        {if(@model, do: @model["id"], else: "Model")}<span :if={@model && @model["variant"]}> ({@model[
          "variant"
        ]})</span>
        · {execution_duration(@ms)}
      </header>
      <div data-response-content class="space-y-1.5">
        <%= for {part, index} <- @parts do %>
          <%= case part["type"] do %>
            <% "text" -> %>
              <.chat_message :if={!blank?(part["text"])} from="agent" text={part["text"]} />
            <% "reasoning" -> %>
              <.reasoning
                :if={!blank?(part["text"])}
                id={"#{@id}-reasoning-#{index}"}
                text={part["text"]}
              />
            <% "tool" -> %>
              <.tool_part part={part} output={@output[part["id"]]} />
            <% _other -> %>
          <% end %>
        <% end %>
        <div
          :if={@message["retry"] && !get_in(@message, ["time", "completed"])}
          id={"#{@id}-retry"}
          data-retry
          class="flex items-center gap-1.5 text-xs text-chip-warning-fg"
        >
          <.icon name="hero-arrow-path-micro" class="size-3.5 shrink-0" />
          <span class="min-w-0 break-words">{retry_text(@message["retry"])}</span>
        </div>
        <div
          :if={@notice}
          data-error
          class="whitespace-pre-wrap break-words text-xs text-chip-error-fg"
        >
          {@notice}
        </div>
      </div>
    </section>
    """
  end

  defp answer_notice(%{"error" => %{} = error}),
    do: "Error: #{error["message"] || error["type"] || "Unknown error"}"

  defp answer_notice(%{"finish" => "length"}), do: "Response was truncated before completion."
  defp answer_notice(_message), do: nil

  defp retry_text(retry) do
    error =
      case retry["error"] do
        %{"message" => message} -> message
        message when is_binary(message) -> message
        _ -> nil
      end

    ["Retrying", retry["attempt"] && "(attempt #{retry["attempt"]})", error && "after: #{error}"]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp idle_text(%{"outcome" => "failed"} = message),
    do: "failed · " <> (get_in(message, ["error", "message"]) || "the agent stopped on an error")

  defp idle_text(_message), do: "stopped"

  defp compaction_text(%{"status" => "running"}), do: "compacting context…"

  defp compaction_text(%{"status" => "failed"} = message),
    do:
      "context compaction failed · " <> (get_in(message, ["error", "message"]) || "unknown error")

  defp compaction_text(_message), do: "context compacted"

  attr :text, :string, required: true

  # Something that happened between the messages: a centred line with a rule on both sides.
  defp rule(assigns) do
    ~H"""
    <div
      data-rule
      class="divider m-0 h-auto gap-2 text-[11px] text-fg-tertiary before:h-px before:bg-base-300 after:h-px after:bg-base-300"
    >
      {@text}
    </div>
    """
  end

  defp tool_parts(%{"content" => content}) when is_list(content),
    do: Enum.filter(content, &(&1["type"] == "tool"))

  defp tool_parts(_message), do: []

  defp failed(calls) do
    case Enum.count(calls, &failed_call?/1) do
      0 -> nil
      count -> "#{count} failed"
    end
  end

  defp failed_call?(%{"state" => %{"status" => "error"}}), do: true

  defp failed_call?(%{"name" => "shell", "state" => %{"status" => "completed"} = state}),
    do: shell_failed?(shell_result(state))

  defp failed_call?(_call), do: false

  defp valid_duration?(ms), do: is_number(ms) and ms >= 0

  defp execution_duration(ms) when ms < 1000, do: "#{round(ms)}ms"
  defp execution_duration(ms) when ms < 60_000, do: "#{Float.round(ms / 1000, 1)}s"
  defp execution_duration(ms), do: duration(round(ms))

  defp duration(ms) when ms < 60_000, do: "#{max(div(ms, 1000), 1)}s"
  defp duration(ms) when ms < 3_600_000, do: "#{div(ms, 60_000)}m #{rem(div(ms, 1000), 60)}s"
  defp duration(ms), do: "#{div(ms, 3_600_000)}h #{rem(div(ms, 60_000), 60)}m"

  # What was done in a turn, in the order it was first done: "Thought, read 4 files, ran 2 commands".
  defp summary(thought?, calls) do
    thought = if thought?, do: ["thought"], else: []
    tools = for call <- calls, do: {done(call["name"]), call}

    done =
      for kind <- tools |> Enum.map(&elem(&1, 0)) |> Enum.uniq() do
        counted(kind, for({^kind, call} <- tools, do: call))
      end

    case thought ++ done do
      [] -> "Worked"
      [first | rest] -> Enum.join([String.capitalize(first) | rest], ", ")
    end
  end

  defp done("shell"), do: :ran
  defp done("read"), do: :read
  defp done(name) when name in ~w(edit write), do: :edited
  defp done(name) when name in ~w(glob grep), do: :searched
  defp done("conductor_set_issue_status"), do: :status
  defp done("subagent"), do: :subagents
  defp done("question"), do: :asked
  defp done("todowrite"), do: :todos
  defp done("webfetch"), do: :fetched
  defp done(_name), do: :used

  defp counted(:ran, calls), do: "ran #{count(length(calls), "command")}"
  defp counted(:read, calls), do: "read #{count(files(calls), "file")}"
  defp counted(:edited, calls), do: "edited #{count(files(calls), "file")}"
  defp counted(:searched, calls), do: "searched #{count(length(calls), "time")}"
  defp counted(:status, _calls), do: "updated the issue status"
  defp counted(:subagents, calls), do: "started #{count(length(calls), "subagent")}"
  defp counted(:asked, _calls), do: "asked a question"
  defp counted(:todos, _calls), do: "updated the todo list"
  defp counted(:fetched, calls), do: "fetched #{count(length(calls), "page")}"
  defp counted(:used, calls), do: "used #{count(length(calls), "tool")}"

  # A file that was read twice is one file.
  defp files(calls) do
    calls
    |> Enum.uniq_by(fn call ->
      case get_in(call, ["state", "input"]) do
        %{"path" => path} -> path
        _ -> call["id"]
      end
    end)
    |> length()
  end

  defp count(1, noun), do: "1 #{noun}"
  defp count(number, noun), do: "#{number} #{noun}s"

  # Markdown as HTML that is safe to show: the text comes from issues and from the agent, so HTML in it is shown as
  # text and what is left is sanitized. A line break in the text stays a line break.
  defp markdown(text) do
    case MDEx.to_html(text,
           # `{...}` after inline code stays text: neither issues nor the agent write attribute syntax.
           extension: [
             strikethrough: true,
             table: true,
             autolink: true,
             tasklist: true,
             inline_code_attributes: false
           ],
           render: [hardbreaks: true, escape: true],
           syntax_highlight: nil,
           sanitize: @markdown_sanitize,
           # Issue text comes from outside; a parse that takes too long is shown as plain text instead.
           budget: [parse_time: @markdown_parse_ms]
         ) do
      {:ok, html} -> Phoenix.HTML.raw(html)
      {:error, _reason} -> plain_text(text)
    end
  end

  defp plain_text(text) do
    html = text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
    Phoenix.HTML.raw("<p>" <> String.replace(html, "\n", "<br>\n") <> "</p>")
  end

  @doc "The start of a text, at most `max` bytes of it and only whole characters, marked when there was more."
  def truncate(nil, _), do: ""
  def truncate(text, max) when byte_size(text) <= max, do: text
  def truncate(text, max), do: Conductor.Text.first_bytes(text, max) <> "\n… (truncated)"

  @doc "The end of a text, as output that is still coming in shows: its last `max` bytes, from a whole character."
  def tail_text(nil, _), do: ""
  def tail_text(text, max) when byte_size(text) <= max, do: text
  def tail_text(text, max), do: "… (truncated)\n" <> Conductor.Text.last_bytes(text, max)
end
