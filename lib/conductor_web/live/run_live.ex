defmodule ConductorWeb.RunLive do
  use ConductorWeb, :live_view
  alias Conductor.{Coordinator, Runs}
  alias Conductor.Runs.Run

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    run = Runs.get_run!(id)
    if connected?(socket), do: Runs.subscribe(id)
    # Conductor's own notes belong with the run details, outside the agent tabs.
    conversations = List.keydelete(Runs.conversations(id), "conductor", 0)

    {:ok,
     socket
     |> assign(
       page_title: run.id,
       run: run,
       conflict: Runs.conflict(id),
       review_fix: Runs.review_fix(id),
       conversations: conversations,
       retryable?: Runs.retryable?(run),
       continuable?: Runs.continuable?(run)
     )
     |> assign(attempts: Runs.other_attempts(run), history: Runs.status_history(id))
     |> assign(inbox: [], lives: %{}, models: Runs.conversation_models(id))
     |> assign(
       ends: Runs.conversation_ends(id),
       compaction_failures: Runs.compaction_failures(id)
     )
     |> assign_questions()
     |> stream(:notes, [])
     |> select(default_conversation(conversations))}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_page={:runs} waiting_count={@waiting_count}>
      <div id="run" class="flex h-[calc(100dvh-2.5rem)] flex-col">
        <div class="shrink-0 border-b border-base-300 bg-base-100">
          <div class="mx-auto max-w-5xl px-4 sm:px-6">
            <.run_header
              run={@run}
              retryable?={@retryable?}
              conflict={@conflict}
              review_fix={@review_fix}
            />
            <div :if={@conversations != []} class="flex items-center">
              <div
                id="conversation-scroll"
                class="min-w-0 flex-1 overflow-x-auto overscroll-x-contain motion-safe:scroll-smooth [scrollbar-width:none]"
              >
                <div
                  role="tablist"
                  aria-label="Conversations"
                  class="tabs tabs-border w-max flex-nowrap"
                  id="conversations"
                >
                  <button
                    :for={{conversation, label, state} <- tabs(@run, @conversations, @ends)}
                    role="tab"
                    id={"tab-#{conversation}"}
                    data-state={state}
                    aria-selected={to_string(@selected == conversation)}
                    title={tab_title(state, @conversations, conversation, @models)}
                    phx-click="select"
                    phx-value-conversation={conversation}
                    class={[
                      "tab h-9 shrink-0 gap-1.5 px-3 text-xs text-fg-secondary transition-colors hover:text-base-content",
                      "before:!left-0 before:!h-0.5 before:!w-full before:!rounded-none",
                      @selected == conversation &&
                        "tab-active !text-base-content [--tab-border-color:var(--link)]"
                    ]}
                  >
                    <.pulse_dot pulse={state == "working"} class={["size-1.5", state_dot(state)]} />
                    {label}
                  </button>
                </div>
              </div>
              <.tab_controls />
            </div>
          </div>
        </div>

        <.error_banner :if={@run.status == :failed && @run.error} error={@run.error} />
        <div
          :if={@compaction_failures[@selected]}
          id="compaction-failure"
          role="alert"
          class="alert alert-warning shrink-0 rounded-none py-2 text-xs"
        >
          <.icon name="hero-exclamation-triangle-micro" class="size-4 shrink-0" />
          <span class="min-w-0 whitespace-pre-wrap break-words">
            Context compaction failed: {@compaction_failures[@selected]}
          </span>
        </div>

        <.message_scroller
          id="transcript-scroller"
          key={@selected}
          class="min-h-40 min-w-0 flex-1"
        >
          <div id="transcript" phx-update="stream" class="space-y-2.5">
            <div
              id="transcript-empty"
              class="hidden py-8 text-center text-sm text-base-content/60 only:block"
            >
              Nothing to show yet.
            </div>
            <div :for={{dom_id, item} <- @streams.items} id={dom_id}>
              <.transcript_item item={item} />
            </div>
          </div>

          <.failed_line
            :if={@run.status == :failed and head?(@conversations, @selected)}
            at={failed_at(@history, @run)}
          />

          <%!-- What the agent is writing now, for an answer that has not come with its text yet. --%>
          <div
            :if={@live_reasoning != "" or @live_text != "" or @live_outputs != []}
            id="live"
            class="space-y-3"
          >
            <.reasoning
              :if={@live_reasoning != ""}
              id="live-thinking"
              text={@live_reasoning}
              streaming={@live_text == ""}
            />
            <.chat_message :if={@live_text != ""} from="agent" text={@live_text} />
            <.tool
              :for={{id, output} <- @live_outputs}
              id={"live-tool-#{id}"}
              name="shell"
              output={output}
              streaming
            />
          </div>

          <%!-- The agent is at work, with nothing to show for it yet; a running tool says so itself. --%>
          <div
            :if={@indicator?}
            id="indicator"
            class="text-base-content/40"
          >
            <span class="loading loading-dots loading-sm" aria-label="The agent is working"></span>
          </div>
        </.message_scroller>
        <.run_details
          run={@run}
          notes={@streams.notes}
          attempts={@attempts}
          history={@history}
          head={head?(@conversations, @selected)}
          model={model(@run, @conversations, @selected, @models)}
        />

        <%!-- Without an open question the prompt sends messages to the head agent. --%>
        <div
          :if={
            @open_questions != [] or @run.status == :completed or @continuable? or
              not Run.terminal?(@run)
          }
          id="prompt-bar"
          class={[
            "shrink-0 border-t border-base-300 py-3",
            if(@open_questions != [],
              do: "bg-row-waiting shadow-[inset_0_2px_0_var(--dot-orange)]",
              else: "bg-base-100"
            )
          ]}
        >
          <div class="mx-auto max-w-5xl px-4 sm:px-6">
            <%= case @open_questions do %>
              <% [q | more] -> %>
                <%!-- A question of one free-text field is answered as a message; a form shows each of its fields. --%>
                <%= if question_mode(q) == :form do %>
                  <.form
                    for={@answer_form}
                    id={"answer-#{dom_key(q.qid)}"}
                    phx-submit="answer"
                    class="flex w-full flex-col gap-2"
                  >
                    <.question_header q={q} more={more} />
                    <input type="hidden" name="qid" value={q.qid} />
                    <div class="flex max-h-[45dvh] flex-col gap-3 overflow-y-auto pe-1">
                      <.question_field
                        :for={field <- q.form["fields"] || []}
                        field={field}
                        form={@answer_form}
                        id={"answer-#{dom_key(q.qid)}-#{dom_key(field["key"])}"}
                      />
                    </div>
                    <div class="flex justify-end">
                      <button
                        type="submit"
                        id={"answer-#{dom_key(q.qid)}-submit"}
                        class="btn btn-primary btn-sm h-7 min-h-0 px-3 text-xs font-medium transition-transform active:scale-[0.98]"
                      >
                        Answer
                      </button>
                    </div>
                  </.form>
                <% else %>
                  <.chat_prompt
                    id={"answer-#{dom_key(q.qid)}"}
                    phx-submit="answer"
                    placeholder="Your answer"
                    submit="Answer"
                    accent
                  >
                    <:header>
                      <.question_header q={q} more={more} label_for={"answer-#{dom_key(q.qid)}-text"} />
                    </:header>
                    <input type="hidden" name="qid" value={q.qid} />
                  </.chat_prompt>
                <% end %>
              <% [] -> %>
                <%!-- A failed run goes on in the same conversation; Retry starts a new attempt instead. --%>
                <.chat_prompt
                  :if={@continuable?}
                  id="continue"
                  phx-submit="message"
                  label="Tell the agent how to go on"
                  placeholder="What to do differently, or leave empty to pick up where it stopped"
                  submit="Continue"
                  hint="Continues this conversation in the same workspace. Retry starts over in a new attempt."
                  optional
                  accent
                />
                <.chat_prompt
                  :if={@run.status == :completed or not Run.terminal?(@run)}
                  id="prompt"
                  phx-submit="message"
                  label="Message the head agent"
                  placeholder={prompt_placeholder(@run.status, head?(@conversations, @selected))}
                  hint={
                    if @run.status == :completed,
                      do: "Continues this conversation and updates the same pull request."
                  }
                  on_stop={abortable?(@run) && show_modal("confirm-abort")}
                  disabled={@run.status not in [:running, :completed]}
                >
                  <:header :if={@inbox != []}>
                    <ul id="inbox" class="space-y-1">
                      <li
                        :for={%{"id" => id} = item <- @inbox}
                        id={"inbox-#{id}"}
                        class="flex items-center gap-2 text-fg-secondary"
                      >
                        <.icon name="hero-clock-micro" class="size-4 shrink-0" />
                        <span class="min-w-0 truncate">
                          {get_in(item, ["payload", "text"]) || "A message"}
                        </span>
                        <span class="shrink-0 text-xs">· waits for the agent</span>
                      </li>
                    </ul>
                  </:header>
                </.chat_prompt>
            <% end %>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end

  # LiveView patches the tabs. Only the two scroll buttons belong to the hook.
  defp tab_controls(assigns) do
    ~H"""
    <div
      id="conversation-controls"
      hidden
      phx-hook=".ConversationControls"
      phx-update="ignore"
      class="flex border-l border-base-300 pl-1"
    >
      <button
        :for={direction <- ~w(left right)}
        type="button"
        id={"scroll-tabs-#{direction}"}
        aria-label={"Scroll conversations #{direction}"}
        aria-controls="conversation-scroll"
        class="btn btn-square btn-ghost btn-sm size-7 text-fg-secondary disabled:opacity-40"
      >
        <.icon
          name={
            if direction == "left", do: "hero-chevron-left-micro", else: "hero-chevron-right-micro"
          }
          class="size-4"
        />
      </button>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".ConversationControls">
      export default {
        mounted() {
          const viewport = document.getElementById("conversation-scroll")
          const tabs = document.getElementById("conversations")
          const [left, right] = this.el.querySelectorAll("button")
          const sync = () => {
            this.el.hidden = tabs.scrollWidth <= viewport.parentElement.clientWidth
            left.disabled = viewport.scrollLeft <= 1
            right.disabled = viewport.scrollLeft + viewport.clientWidth >= viewport.scrollWidth - 1
          }

          left.onclick = () => viewport.scrollBy({left: -0.8 * viewport.clientWidth})
          right.onclick = () => viewport.scrollBy({left: 0.8 * viewport.clientWidth})
          viewport.addEventListener("scroll", sync, {passive: true})
          this.stopListening = () => viewport.removeEventListener("scroll", sync)
          this.observer = new ResizeObserver(sync)
          this.observer.observe(tabs)
          this.observer.observe(viewport.parentElement)
        },

        destroyed() {
          this.stopListening()
          this.observer.disconnect()
        }
      }
    </script>
    """
  end

  attr :run, Run, required: true

  attr :retryable?, :boolean, required: true
  attr :conflict, :map, required: true
  attr :review_fix, :map, required: true

  # The strip under the app header: where the run is, what it is and how it stands, and what can be done with it.
  defp run_header(assigns) do
    assigns = assign(assigns, snapshot: assigns.run.issue_snapshot || %{})

    ~H"""
    <section
      id="run-header"
      class="grid grid-cols-[minmax(0,1fr)_auto] items-center gap-x-3 gap-y-1 pb-2 pt-3"
    >
      <div class="flex min-w-0 items-center gap-1.5 text-xs text-fg-secondary">
        <.link
          navigate={~p"/"}
          id="run-back"
          class="text-xs text-fg-secondary transition-colors hover:text-link-hover hover:underline"
        >
          Runs
        </.link>
        <.icon name="hero-chevron-right-micro" class="size-3 shrink-0 text-fg-faint" />
        <span id="run-id" class="truncate font-mono text-[11px]" title={@run.id}>{@run.id}</span>
      </div>
      <h1
        id="run-title"
        class="col-span-full row-start-2 text-lg font-semibold leading-snug [overflow-wrap:anywhere] sm:col-span-1"
      >
        <span id="run-summary" class="line-clamp-2" title={@snapshot["summary"]}>{@snapshot["summary"] ||
          @run.issue_key}</span>
      </h1>
      <div class="col-span-full row-start-3 mt-0.5 flex flex-wrap items-center gap-x-3 gap-y-1.5 text-xs text-fg-secondary sm:col-span-1">
        <.status_badge id="run-status" status={@run.status} />
        <span
          :if={@run.branch}
          id="run-branch"
          class="inline-flex min-w-0 items-center gap-1 break-all font-mono"
        >
          <.icon name="hero-share-micro" class="size-3.5 shrink-0" />
          {@run.branch}
        </span>
        <a
          :if={@run.pr_url}
          id="run-pr-link"
          href={@run.pr_url}
          target="_blank"
          rel="noopener"
          class="inline-flex items-center gap-1 break-all font-medium text-link transition-colors hover:text-link-hover hover:underline"
        >
          PR {pr_label(@run.pr_url)}
          <.icon name="hero-arrow-top-right-on-square-micro" class="size-3.5 shrink-0" />
        </a>
        <span id="run-started" class="inline-flex items-center gap-1 tabular-nums">
          <.icon name="hero-clock-micro" class="size-3.5" />{started(@run)}
        </span>
        <span
          :if={
            @review_fix["status"] && !@conflict["status"] &&
              (@run.status == :completed ||
                 (@run.status == :running && @review_fix["status"] == "fixing"))
          }
          id="run-review-fix"
          role="status"
          class={[
            "inline-flex min-w-0 items-center gap-1",
            @review_fix["status"] in ["workspace", "unchanged", "blocked"] && "text-chip-warning-fg"
          ]}
        >
          <.icon name="hero-chat-bubble-left-ellipsis-micro" class="size-3.5 shrink-0" />
          {review_fix_text(@review_fix["status"])}
        </span>
        <span
          :if={@conflict["status"] && @run.status in [:completed, :running]}
          id="run-conflict"
          role="status"
          class={[
            "inline-flex min-w-0 items-center gap-1 [overflow-wrap:anywhere]",
            @conflict["status"] not in ["resolving", "review_requested"] && "text-chip-warning-fg"
          ]}
        >
          <.icon name="hero-arrows-right-left-micro" class="size-3.5 shrink-0" />
          {conflict_text(@conflict)}
        </span>
        <%= if @run.status == :completed && @conflict["status"] == "manual" do %>
          <% dialog = "confirm-repair-#{@conflict["head"]}" %>
          <button
            type="button"
            id="resolve-conflict"
            aria-haspopup="dialog"
            aria-controls={dialog}
            phx-click={show_modal(dialog)}
            class="btn btn-xs h-6 gap-1 border-line-strong bg-base-100 px-2 font-medium hover:bg-base-200"
          >
            Resolve conflict
          </button>
          <.confirm_modal
            id={dialog}
            title={"Resolve conflicts on PR ##{@conflict["pr"]}?"}
            confirm="Resolve once"
            destructive={false}
            on_confirm={JS.push("resolve_once", value: %{head: @conflict["head"]})}
          >
            The agent will merge <code>{@conflict["base"]}</code> into <code>{@run.branch}</code>,
            run checks and push the fix. Conductor will request a fresh Codex review before merging.
            You can enable automatic repairs for this project in Config.
          </.confirm_modal>
        <% end %>
      </div>
      <div class="col-start-2 row-start-1 flex items-center gap-1.5 sm:row-span-3">
        <a
          :if={@snapshot["url"]}
          id="open-issue"
          href={@snapshot["url"]}
          target="_blank"
          rel="noopener"
          class="btn btn-ghost btn-sm h-8 gap-1.5 px-2 text-xs font-medium text-fg-secondary hover:text-base-content"
          title="Open issue"
        >
          <span class="hidden sm:inline">Open issue</span>
          <span class="sm:hidden">Issue</span>
          <.icon name="hero-arrow-top-right-on-square-micro" class="size-3.5" />
        </a>
        <button
          id="show-run-details"
          type="button"
          aria-haspopup="dialog"
          aria-controls="run-details-dialog"
          phx-click={show_modal("run-details-dialog") |> JS.push("load_notes")}
          class="btn btn-sm h-8 gap-1.5 border-line-strong bg-base-100 px-2.5 text-xs font-medium transition-colors hover:bg-base-200"
        >
          <.icon name="hero-view-columns-micro" class="size-4 text-fg-secondary" /> Details
        </button>
        <button
          :if={@retryable?}
          id="retry"
          phx-click="retry"
          class="btn btn-sm btn-primary h-8 px-2.5 text-xs font-medium"
        >
          Retry
        </button>
        <button
          :if={abortable?(@run)}
          id="abort"
          phx-click={show_modal("confirm-abort")}
          class="btn btn-sm h-8 border-chip-error-line bg-base-100 px-2.5 text-xs font-medium text-chip-error-fg"
        >
          Abort
        </button>
        <.confirm_modal
          :if={abortable?(@run)}
          id="confirm-abort"
          title="Abort this run?"
          confirm="Abort"
          on_confirm={JS.push("abort")}
        >
          The agent stops and the run is marked as failed.
        </.confirm_modal>
      </div>
    </section>
    """
  end

  defp review_fix_text("queued"), do: "Codex fix waiting for a free slot"
  defp review_fix_text("blocked"), do: "Codex fix could not start · retrying on the next poll"
  defp review_fix_text("workspace"), do: "Codex fix needs a clean checkout of the reviewed commit"
  defp review_fix_text("fixing"), do: "Addressing Codex findings"
  defp review_fix_text("unchanged"), do: "No new fix verified · check the workspace"
  defp review_fix_text("pushed"), do: "Verifying the fix on GitHub"
  defp review_fix_text("review_requested"), do: "Fresh Codex review requested"

  defp conflict_text(%{"status" => "review_requested"}), do: "Fresh Codex review requested"

  defp conflict_text(%{"status" => "manual", "base" => base}),
    do: "Conflict with #{base} · automatic repair off"

  defp conflict_text(%{"status" => "resolving", "base" => base}),
    do: "Resolving conflicts with #{base}"

  defp conflict_text(%{"status" => "queued", "base" => base}),
    do: "Conflict with #{base} · waiting for a free slot"

  defp conflict_text(%{"status" => "workspace", "base" => base}),
    do: "Conflict with #{base} · check the workspace"

  defp conflict_text(%{"status" => "unresolved", "base" => base}),
    do: "Conflict with #{base} still needs attention"

  defp conflict_text(%{"base" => base}), do: "Merge conflict with #{base}"

  attr :error, :string, required: true

  # Why a failed run failed, as it was reported: line breaks kept.
  defp error_banner(assigns) do
    ~H"""
    <div
      id="run-error"
      role="alert"
      class="flex shrink-0 items-start gap-2 border-b border-chip-error-line bg-chip-error-bg px-3 py-2 text-xs text-chip-error-fg"
    >
      <.icon name="hero-exclamation-triangle-micro" class="mt-px size-3.5 shrink-0" />
      <span
        id="run-error-text"
        class="max-h-40 min-w-0 overflow-y-auto whitespace-pre-wrap break-words font-mono"
      >{@error}</span>
    </div>
    """
  end

  attr :run, Run, required: true
  attr :attempts, :list, required: true, doc: "the other runs of the same issue"
  attr :notes, :any, required: true

  attr :history, :list,
    required: true,
    doc: "the statuses the run has had, see `Runs.status_history/1`"

  attr :head, :boolean,
    required: true,
    doc: "whether the conversation on show is the head agent's"

  attr :model, :map, required: true, doc: "the model choice of the conversation on show, or nil"

  # The browser owns the dialog's open state. The contents still receive live run updates.
  defp run_details(assigns) do
    ~H"""
    <dialog
      id="run-details-dialog"
      aria-labelledby="run-details-title"
      phx-mounted={JS.ignore_attributes("open")}
      class="modal modal-end"
    >
      <div class="modal-box flex h-full max-h-none w-full max-w-[26rem] flex-col overflow-hidden rounded-none border-l border-base-300 p-0 text-[13px]">
        <header class="flex shrink-0 items-center justify-between gap-3 border-b border-base-300 px-5 py-4">
          <div class="min-w-0">
            <h2 id="run-details-title" class="text-base font-semibold">Run details</h2>
            <p class="mt-1 break-all font-mono text-xs text-fg-secondary">{@run.id}</p>
          </div>
          <form method="dialog" id="close-run-details-form">
            <button
              id="close-run-details"
              class="btn btn-ghost btn-sm btn-square"
              aria-label="Close run details"
            >
              <.icon name="hero-x-mark-micro" class="size-4" />
            </button>
          </form>
        </header>
        <div class="min-h-0 flex-1 divide-y divide-base-300 overflow-y-auto overscroll-contain px-5">
          <dl id="run-details" class="grid grid-cols-[6rem_minmax(0,1fr)] gap-x-3 gap-y-3 py-5">
            <dt class="text-fg-secondary">Project</dt>
            <dd id="run-project" class="break-all">
              {if @run.project,
                do: "#{@run.project.project_owner}/#{@run.project.project_number}",
                else: "—"}
            </dd>

            <dt class="text-fg-secondary">Repository</dt>
            <dd id="run-repository" class="break-all font-mono">
              {(@run.project && @run.project.repo && @run.project.repo.name) || "—"}
            </dd>

            <dt id="run-model-label" class="text-fg-secondary">
              {if @head, do: "Head model", else: "Model"}
            </dt>
            <dd id="run-model" class="min-w-0">
              <span :if={@model} id="run-model-id" class="break-all font-mono">{model_id(@model)}</span>
              <span :if={@model && @model["variant"]} id="run-model-variant" class="text-fg-secondary">
                · {@model["variant"]}
              </span>
              <span :if={!@model} class="text-fg-secondary">
                <%!-- The head's model is chosen when the run is provisioned; a subagent's shows once it answers. --%>
                {cond do
                  not @head -> "Not known yet"
                  Run.terminal?(@run) -> "None: the run ended before it started"
                  true -> "Not chosen yet"
                end}
              </span>
            </dd>

            <dt class="text-fg-secondary">Attempt</dt>
            <dd id="run-attempts" class="flex min-w-0 flex-col gap-0.5">
              <span id="run-attempt">{@run.attempt}</span>
              <span
                :for={other <- @attempts}
                id={"attempt-#{other.id}"}
                class="flex items-center gap-1.5"
              >
                <.link
                  navigate={~p"/runs/#{other.id}"}
                  class="truncate font-mono text-link transition-colors hover:text-link-hover hover:underline"
                >
                  {other.id}
                </.link>
                <span
                  data-status={other.status}
                  class={["shrink-0 text-[11px]", status_text(other.status)]}
                >
                  {status_label(other.status)}
                </span>
              </span>
            </dd>

            <dt class={["text-fg-secondary", @run.workspace_path && "col-span-full"]}>Workspace</dt>
            <dd id="run-workspace" class={["min-w-0", @run.workspace_path && "col-span-full -mt-1"]}>
              <span
                :if={@run.workspace_path}
                class="block select-all rounded-field bg-base-200 px-3 py-2 font-mono text-xs leading-relaxed [overflow-wrap:anywhere]"
              >{@run.workspace_path}</span>
              <span :if={!@run.workspace_path} class="text-fg-secondary">
                {if Run.terminal?(@run), do: "Removed", else: "Not created yet"}
              </span>
            </dd>
          </dl>
          <.timeline :if={@history != []} history={@history} />
          <div id="run-notes" phx-update="stream" class="divide-y divide-base-300 empty:hidden">
            <div :for={{dom_id, note} <- @notes} id={dom_id}>
              <.transcript_item item={note} />
            </div>
          </div>
          <.classification_audit run={@run} />
        </div>
      </div>
      <form method="dialog" class="modal-backdrop" id="run-details-backdrop">
        <button aria-label="Dismiss run details" tabindex="-1">Close</button>
      </form>
    </dialog>
    """
  end

  attr :run, Run, required: true

  defp classification_audit(assigns) do
    [snapshot | _] = issues = Run.issues(assigns.run)

    rows =
      Enum.map(issues, fn issue ->
        key = issue["key"] || assigns.run.issue_key
        tier = if issue == snapshot, do: "head", else: Conductor.Prompt.complexity(issue)
        models = assigns.run.models || %{}
        chosen = models[tier] || models["high"] || models["head"]
        audit = (assigns.run.classifications || %{})[key]
        suggested = if audit, do: models[audit["complexity"]] || models["head"]
        %{key: key, tier: tier, chosen: chosen, audit: audit, suggested: suggested}
      end)

    assigns = assign(assigns, :rows, rows)

    ~H"""
    <details id="classification-audit" class="group pb-4" phx-mounted={JS.ignore_attributes("open")}>
      <summary class="flex cursor-pointer list-none items-center gap-2 py-4 font-semibold transition-colors hover:text-link [&::-webkit-details-marker]:hidden">
        Size audit
        <span class="badge badge-sm border-base-300 bg-base-200 text-[11px] font-normal text-fg-secondary">Shadow mode</span>
        <.icon
          name="hero-chevron-down-micro"
          class="ml-auto size-4 motion-safe:transition-transform group-open:rotate-180"
        />
      </summary>
      <p class="text-xs text-fg-secondary">Suggestions do not change routing.</p>
      <div
        :for={row <- @rows}
        data-issue-key={row.key}
        class="mt-3 space-y-1 rounded-field bg-base-200 p-3 text-xs [overflow-wrap:anywhere]"
      >
        <p class="flex items-center justify-between gap-2">
          <span class="font-mono font-semibold">{row.key}</span>
          <span :if={row.audit} class="text-fg-secondary">{row.audit["status"]} · {row.audit[
            "complexity"
          ]}</span>
        </p>
        <p>Chosen · {row.tier} · {if row.chosen, do: model_id(row.chosen), else: "Not recorded"}</p>
        <%= if row.audit do %>
          <p :if={row.audit["status"] == "suggested"}>
            Suggested · {row.audit["complexity"]} · {if row.suggested,
              do: model_id(row.suggested),
              else: "Not configured"}
          </p>
          <p class="break-words text-fg-secondary">{row.audit["reason"]}</p>
          <p :if={is_number(row.audit["confidence"])} data-confidence class="text-fg-secondary">
            Confidence {round(row.audit["confidence"] * 100)}%
          </p>
          <p
            :if={
              row.audit["provider"] || row.audit["model"] || row.audit["latency_ms"] not in [nil, 0]
            }
            class="text-fg-secondary"
          >
            {row.audit["provider"] || "—"}/{row.audit["model"] || "—"} · {row.audit["latency_ms"]} ms
          </p>
        <% else %>
          <p class="text-fg-secondary">Not recorded</p>
        <% end %>
      </div>
    </details>
    """
  end

  attr :history, :list, required: true

  # The statuses the run has had, the first first.
  defp timeline(assigns) do
    ~H"""
    <section id="run-timeline" aria-labelledby="run-timeline-title" class="py-5">
      <h2 id="run-timeline-title" class="mb-3 font-semibold">Timeline</h2>
      <ol id="run-timeline-entries">
        <li
          :for={entry <- @history}
          id={"timeline-#{entry.id}"}
          data-status={entry.status}
          class="relative flex items-center gap-3 pb-3 last:pb-0 before:absolute before:left-[3px] before:top-2 before:h-full before:w-px before:bg-base-300 last:before:hidden"
        >
          <span class={[
            "relative size-[7px] shrink-0 rounded-full ring-4 ring-base-100",
            status_dot(entry.status)
          ]}></span>
          <span class="min-w-0 flex-1">{status_label(entry.status)}</span>
          <time datetime={DateTime.to_iso8601(entry.at)} class="tabular-nums text-fg-secondary">
            {local_time(entry.at)}
          </time>
        </li>
      </ol>
    </section>
    """
  end

  attr :at, DateTime, required: true

  # How the transcript of a failed run ends: a note as the transcript's other notes, in the colour of an error.
  # It takes back most of the room the scroller leaves between its parts, to follow the last item as one of them.
  defp failed_line(assigns) do
    ~H"""
    <div
      id="run-failed-line"
      class="divider m-0 -mt-2.5 h-auto gap-2 text-[11px] text-chip-error-fg before:h-px before:bg-base-300 after:h-px after:bg-base-300"
    >
      <span>
        status → failed · <time datetime={DateTime.to_iso8601(@at)}>{local_time(@at)}</time>
      </span>
    </div>
    """
  end

  # When the run failed: the last time it got that status, or its last update for a run without a history.
  defp failed_at(history, run) do
    case Enum.find(Enum.reverse(history), &(&1.status == :failed)) do
      %{at: at} -> at
      nil -> run.updated_at
    end
  end

  # The colour of a status as a dot, as the status chip has it.
  defp status_dot(:completed), do: "bg-primary"
  defp status_dot(:merged), do: "bg-dot-green"
  defp status_dot(:failed), do: "bg-dot-red"
  defp status_dot(:waiting_for_input), do: "bg-dot-orange"
  defp status_dot(:picked_up), do: "bg-dot-grey"
  defp status_dot(_status), do: "bg-dot-blue"

  defp abortable?(run), do: not Run.terminal?(run) and run.status != :handing_off

  # When the run was picked up, and how long it has taken since, as the runs table counts it.
  defp started(%{status: :picked_up} = run), do: "picked up #{local_time(run.inserted_at)}"
  defp started(run), do: "started #{local_time(run.inserted_at)} · #{run_duration(run)}"

  # A pull request by its number (`#221`) when the link ends in one, by the link itself otherwise.
  defp pr_label(url) do
    case Regex.run(~r{/pull/(\d+)/?$}, url) do
      [_, number] -> "##{number}"
      nil -> url
    end
  end

  defp status_text(:failed), do: "text-chip-error-fg"
  defp status_text(:completed), do: "text-primary"
  defp status_text(:merged), do: "text-chip-success-fg"
  defp status_text(:waiting_for_input), do: "text-chip-warning-fg"
  defp status_text(:picked_up), do: "text-fg-secondary"
  defp status_text(_status), do: "text-chip-info-fg"

  attr :q, :map, required: true
  attr :more, :list, required: true

  attr :label_for, :string,
    default: nil,
    doc: "the field the question's text labels, for a one-field question"

  # Who asks, when, how many more wait, and the question itself.
  defp question_header(assigns) do
    ~H"""
    <div id={"question-#{dom_key(@q.qid)}"} class="flex items-start gap-1.5">
      <.icon
        name="hero-chat-bubble-left-ellipsis-micro"
        class="mt-px size-4 shrink-0 text-warning"
      />
      <div class="min-w-0">
        <div class="text-[11px] font-medium text-chip-warning-fg">
          The agent asks
          <span class="font-normal text-fg-secondary">
            · {local_time(@q.inserted_at)}
          </span>
          <span
            :if={@more != []}
            id="questions-more"
            class="font-normal text-fg-secondary"
          >
            · {length(@more)} more after this
          </span>
        </div>
        <%!-- pre-wrap keeps the question's line breaks, so no whitespace around the text --%>
        <label
          :if={@label_for}
          for={@label_for}
          class="block max-h-40 overflow-y-auto whitespace-pre-wrap"
          phx-no-format
        >{@q.text}</label>
      </div>
    </div>
    """
  end

  attr :field, :map, required: true, doc: "a field of an opencode form"
  attr :form, Phoenix.HTML.Form, required: true
  attr :id, :string, required: true

  # A field of a question form, as its type asks: a choice of one (radio buttons), of several (checkboxes), a
  # yes or no (a toggle), or text. A field that takes a custom answer has a text field beside its options.
  defp question_field(%{field: %{"type" => type}} = assigns) when type in ["single", "multi"] do
    ~H"""
    <fieldset id={@id} data-field-type={@field["type"]} class="fieldset min-w-0 gap-1 p-0">
      <legend class="fieldset-legend p-0 text-[13px] font-medium text-base-content">
        {@field["title"]}
      </legend>
      <p :if={@field["description"]} class="text-xs text-fg-secondary">{@field["description"]}</p>
      <%= for {option, index} <- Enum.with_index(@field["options"] || []) do %>
        <.input
          :if={@field["type"] == "single"}
          type="radio"
          id={"#{@id}-#{index}"}
          name={"answer[#{@field["key"]}]"}
          value={option["label"]}
          label={option["label"]}
          description={option["description"]}
          class="radio radio-xs radio-primary"
        />
        <.input
          :if={@field["type"] == "multi"}
          type="checkbox"
          id={"#{@id}-#{index}"}
          name={"answer[#{@field["key"]}][]"}
          checked_value={option["label"]}
          label={option["label"]}
          description={option["description"]}
          class="checkbox checkbox-xs checkbox-primary"
        />
      <% end %>
      <.input
        :if={@field["custom"]}
        id={"#{@id}-custom"}
        name={"custom[#{@field["key"]}]"}
        value=""
        placeholder={
          if(@field["options"] in [nil, []], do: "Your answer", else: "Or your own answer")
        }
      />
    </fieldset>
    """
  end

  defp question_field(%{field: %{"type" => "confirm"}} = assigns) do
    ~H"""
    <div id={@id} data-field-type="confirm" class="min-w-0">
      <.input
        type="checkbox"
        id={"#{@id}-toggle"}
        name={"answer[#{@field["key"]}]"}
        value={false}
        label={@field["title"]}
        class="toggle toggle-sm toggle-primary"
      />
      <p :if={@field["description"]} class="-mt-1 pl-10 text-xs text-fg-secondary">
        {@field["description"]}
      </p>
    </div>
    """
  end

  defp question_field(assigns) do
    ~H"""
    <div id={@id} data-field-type={@field["type"]} class="min-w-0">
      <.input
        field={@form[@field["key"]]}
        id={"#{@id}-text"}
        type="textarea"
        rows="2"
        label={@field["title"]}
        placeholder={@field["description"]}
      />
    </div>
    """
  end

  @impl true
  # Setup output can be large. Fetch it only when the details are opened.
  def handle_event("load_notes", _params, socket) do
    events = Runs.list_events(socket.assigns.run.id, "conductor")
    {notes, _} = transcript("conductor", "conductor", events)
    {:noreply, stream(socket, :notes, notes, reset: true)}
  end

  def handle_event("select", %{"conversation" => conversation}, socket) do
    {:noreply, select(socket, conversation)}
  end

  def handle_event("answer", %{"qid" => qid} = params, socket) do
    case Enum.find(socket.assigns.open_questions, &(&1.qid == qid)) do
      nil ->
        {:noreply,
         socket |> assign_questions() |> put_flash(:error, "This question is no longer open")}

      question ->
        case Coordinator.answer(socket.assigns.run.id, qid, answer(question, params)) do
          {:ok, _} ->
            {:noreply, socket |> assign_questions() |> put_flash(:info, "Answer sent")}

          {:error, reason} ->
            {:noreply,
             put_flash(socket, :error, "Could not send the answer: #{Reason.text(reason)}")}
        end
    end
  end

  def handle_event("message", %{"text" => text}, socket) do
    form = if socket.assigns.run.status == :failed, do: "continue", else: "prompt"

    case Coordinator.message(socket.assigns.run.id, String.trim(text)) do
      {:ok, _id} ->
        {:noreply, push_event(socket, "prompt:sent", %{id: form})}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, message_error(reason))}
    end
  end

  def handle_event("resolve_once", %{"head" => head}, socket) do
    case Coordinator.resolve_once(socket.assigns.run.id, head) do
      {:ok, _} ->
        {:noreply, socket}

      {:error, :stale_conflict} ->
        {:noreply,
         put_flash(socket, :error, "The run or reviewed commit has changed. Check the PR.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Could not start repair. #{Reason.text(reason)}")}
    end
  end

  def handle_event("abort", _params, socket) do
    case Coordinator.abort(socket.assigns.run.id) do
      {:ok, _} ->
        {:noreply, put_flash(socket, :info, "Aborting…")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Cannot abort: #{Reason.text(reason)}")}
    end
  end

  def handle_event("retry", _params, socket) do
    case Coordinator.retry(socket.assigns.run.id) do
      {:ok, run} ->
        {:noreply, push_navigate(socket, to: ~p"/runs/#{run.id}")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Cannot retry: #{Reason.text(reason)}")}
    end
  end

  # How a question is answered: Conductor's own (no form) with text, a form of one free-text field as a message,
  # any other form field by field.
  defp question_mode(%{form: %{"fields" => [%{"type" => "text"} = field]}}),
    do: if(field["options"] in [nil, []], do: {:field, field["key"]}, else: :form)

  defp question_mode(%{form: %{"fields" => [_ | _]}}), do: :form
  defp question_mode(_question), do: :text

  defp answer(question, params) do
    case question_mode(question) do
      :text ->
        String.trim(params["text"] || "")

      {:field, key} ->
        %{key => String.trim(params["text"] || "")}

      :form ->
        form_reply(question.form["fields"], params["answer"] || %{}, params["custom"] || %{})
    end
  end

  # A reply to a form: per field its text, the label chosen (or the custom answer typed instead), the labels
  # chosen (and the custom answer), or yes or no.
  defp form_reply(fields, answers, custom) do
    Map.new(fields, fn %{"key" => key} = field ->
      typed = String.trim(custom[key] || "")

      value =
        case field["type"] do
          "single" ->
            if typed != "", do: typed, else: answers[key] || ""

          "multi" ->
            chosen = answers[key] |> List.wrap() |> Enum.reject(&(&1 == ""))
            if typed != "", do: chosen ++ [typed], else: chosen

          "confirm" ->
            answers[key] == "true"

          _text ->
            text = String.trim(answers[key] || "")
            if text == "", do: typed, else: text
        end

      {key, value}
    end)
  end

  @impl true
  # Another run: it only matters here as another attempt of the same issue.
  def handle_info(
        {:run_updated, %{id: id} = other},
        %{assigns: %{run: %{id: current} = run}} = socket
      )
      when id != current do
    if Map.get(other, :issue_key) == run.issue_key,
      do:
        {:noreply,
         assign(socket,
           attempts: Runs.other_attempts(run),
           retryable?: Runs.retryable?(run),
           continuable?: Runs.continuable?(run)
         )},
      else: {:noreply, socket}
  end

  def handle_info({:run_updated, run}, socket) do
    run = Runs.get_run!(run.id)
    socket = if Run.terminal?(run), do: assign(socket, inbox: []), else: socket

    {:noreply,
     socket
     |> assign(
       run: run,
       history: Runs.status_history(run.id),
       retryable?: Runs.retryable?(run),
       continuable?: Runs.continuable?(run)
     )
     |> assign_live()}
  end

  def handle_info({:question, _question}, socket), do: {:noreply, assign_questions(socket)}

  def handle_info({:conflict_updated, conflict}, socket),
    do: {:noreply, assign(socket, conflict: conflict)}

  def handle_info({:review_fix_updated, fix}, socket),
    do: {:noreply, assign(socket, review_fix: fix)}

  def handle_info({:question_withdrawn, _question}, socket),
    do: {:noreply, assign_questions(socket)}

  def handle_info({:agent_event, %{conversation: conversation, role: role, event: event}}, socket) do
    # Messages go to the head agent, whichever conversation is on show.
    socket = if role == "head", do: track_inbox(socket, event), else: socket
    previous = socket.assigns.lives[conversation]

    socket =
      socket
      |> track_live(conversation, event)
      |> track_model(conversation, event)
      |> track_end(conversation, event)
      |> track_compaction(conversation, event)

    socket =
      if List.keymember?(socket.assigns.conversations, conversation, 0) do
        socket
      else
        conversations = socket.assigns.conversations ++ [{conversation, role}]
        socket = assign(socket, conversations: conversations)
        if socket.assigns.selected, do: socket, else: select(socket, conversation)
      end

    if conversation == socket.assigns.selected do
      {:noreply, socket |> apply_event(conversation, event, previous) |> assign_live()}
    else
      {:noreply, socket}
    end
  end

  # What waits in the head agent's inbox: the messages it has not read yet.
  defp track_inbox(socket, %{"live" => %{"inbox" => items}}) when is_list(items),
    do: assign(socket, inbox: items)

  defp track_inbox(socket, _event), do: socket

  # The newest live state of each conversation, so the one put on show is shown as it is.
  defp track_live(socket, conversation, %{"live" => %{} = live}),
    do: assign(socket, lives: Map.put(socket.assigns.lives, conversation, live))

  defp track_live(socket, _conversation, _event), do: socket

  # The model of a conversation is the one its first answer names; a snapshot may bring answers this page missed.
  defp track_model(%{assigns: %{models: models}} = socket, conversation, _event)
       when is_map_key(models, conversation),
       do: socket

  defp track_model(socket, _conversation, %{"type" => "snapshot"}),
    do: assign(socket, models: Runs.conversation_models(socket.assigns.run.id))

  defp track_model(socket, conversation, event) do
    case Enum.find_value(messages(event), &Runs.message_model/1) do
      nil -> socket
      model -> assign(socket, models: Map.put(socket.assigns.models, conversation, model))
    end
  end

  # How a conversation last left off, from its newest message; while it is busy it is at work, whatever that says.
  defp track_end(socket, _conversation, %{"type" => "snapshot"}),
    do: assign(socket, ends: Runs.conversation_ends(socket.assigns.run.id))

  defp track_end(socket, conversation, event) do
    last =
      event
      |> messages()
      |> Enum.reject(&(&1["type"] == "compaction"))
      |> Enum.max_by(&(get_in(&1, ["time", "created"]) || 0), fn -> nil end)

    ended =
      cond do
        match?(%{"live" => %{"busy" => true}}, event) -> :working
        last -> Runs.conversation_end(last)
        true -> nil
      end

    if ended,
      do: assign(socket, ends: Map.put(socket.assigns.ends, conversation, ended)),
      else: socket
  end

  # A conversation's last compaction says whether its context could be compacted.
  defp track_compaction(socket, _conversation, %{"type" => "snapshot"}),
    do: assign(socket, compaction_failures: Runs.compaction_failures(socket.assigns.run.id))

  defp track_compaction(socket, conversation, event) do
    Enum.reduce(messages(event), socket, fn
      %{"type" => "compaction", "status" => "failed"} = message, socket ->
        error = get_in(message, ["error", "message"]) || "Compaction failed"
        failures = Map.put(socket.assigns.compaction_failures, conversation, error)
        assign(socket, compaction_failures: failures)

      %{"type" => "compaction", "status" => "completed"}, socket ->
        assign(socket,
          compaction_failures: Map.delete(socket.assigns.compaction_failures, conversation)
        )

      _message, socket ->
        socket
    end)
  end

  defp messages(event) do
    (event["messages"] || [])
    |> Enum.filter(&is_map/1)
    |> Enum.sort_by(&(get_in(&1, ["time", "created"]) || 0))
  end

  # A snapshot follows an attach; the database already holds its messages, so reload from there.
  defp apply_event(socket, conversation, %{"type" => "snapshot"}, _previous),
    do: select(socket, conversation)

  # Messages come before the live state they go with: an answer is in the transcript before its stream goes away.
  defp apply_event(socket, conversation, event, previous) do
    result =
      Enum.reduce_while(messages(event), {socket.assigns.transcript, []}, fn message,
                                                                             {state, ops} ->
        case add_entry(state, message["id"], message["type"], message) do
          {:ok, state, more} -> {:cont, {state, ops ++ more}}
          :reload -> {:halt, :reload}
        end
      end)

    case result do
      :reload ->
        select(socket, conversation)

      {state, ops} ->
        socket
        |> assign(transcript: state)
        |> apply_ops(ops)
        |> refresh_outputs(previous)
    end
  end

  # A message can add an answer and fold it in the same update. LiveView keeps pending inserts even when a delete
  # follows them in the same render, so only the last operation on each item is published.
  defp apply_ops(socket, ops) do
    ops
    |> Enum.reverse()
    |> Enum.uniq_by(fn
      {:insert, item} -> item.id
      {:delete, id} -> id
    end)
    |> Enum.reverse()
    |> Enum.reduce(socket, fn
      {:insert, item}, socket -> stream_insert(socket, :items, with_output(socket, item))
      {:delete, id}, socket -> stream_delete_by_dom_id(socket, :items, "items-" <> id)
    end)
  end

  # The output a running shell command has put out so far shows on its call; the answers whose calls got more of
  # it are shown again.
  defp refresh_outputs(socket, previous) do
    before = (previous || %{})["output"] || %{}
    now = outputs(socket)

    if before == now do
      socket
    else
      changed =
        Enum.filter(Map.keys(Map.merge(before, now)), &(before[&1] != now[&1])) |> MapSet.new()

      socket.assigns.transcript.turn
      |> Enum.filter(fn message -> Enum.any?(call_ids(message), &MapSet.member?(changed, &1)) end)
      |> Enum.reduce(socket, fn message, socket ->
        item = %{
          id: item_id(socket.assigns.selected, message["id"]),
          kind: "assistant",
          message: message,
          output: %{}
        }

        stream_insert(socket, :items, with_output(socket, item))
      end)
    end
  end

  defp with_output(socket, %{kind: "assistant", message: message} = item),
    do: %{item | output: Map.take(outputs(socket), call_ids(message))}

  defp with_output(_socket, item), do: item

  defp outputs(socket),
    do: (socket.assigns.lives[socket.assigns.selected] || %{})["output"] || %{}

  defp select(socket, conversation) do
    role =
      case List.keyfind(socket.assigns.conversations, conversation, 0) do
        {_conversation, role} -> role
        nil -> "head"
      end

    events = if conversation, do: Runs.list_events(socket.assigns.run.id, conversation), else: []
    {items, state} = transcript(conversation, role, events)
    socket = assign(socket, selected: conversation, transcript: state)

    socket
    |> stream(:items, Enum.map(items, &with_output(socket, &1)), reset: true)
    |> assign_live()
  end

  # What the conversation on show is doing now: the answer it is writing, the output of commands whose answer is
  # not shown yet, and whether it is at work with nothing to show for it.
  defp assign_live(socket) do
    %{selected: selected, transcript: transcript, run: run} = socket.assigns
    live = socket.assigns.lives[selected]
    turn = transcript.turn
    streaming = (live || %{})["streaming"] || %{}
    message = Enum.find(turn, &(&1["id"] == streaming["message"]))
    done? = message == nil and MapSet.member?(transcript.known, streaming["message"])

    shown = fn type ->
      text = streaming[type] || ""
      if done? or (message && has_part?(message, type)), do: "", else: text
    end

    calls = turn |> Enum.flat_map(&call_ids/1) |> MapSet.new()

    live_outputs =
      for {id, output} <- (live || %{})["output"] || %{},
          output != "",
          not MapSet.member?(calls, id),
          do: {id, output |> Conductor.Text.printable() |> tail_text(8000)}

    busy =
      case live do
        nil ->
          run.status == :running and latest_attempt?(socket.assigns.conversations, selected) and
            socket.assigns.ends[selected] in [nil, :working]

        live ->
          live["busy"] == true
      end

    text = shown.("text")
    reasoning = shown.("reasoning")

    # The outputs are a plain assign: a turn has a few commands running at most, replaced on every update.
    assign(socket,
      live_text: text,
      live_reasoning: reasoning,
      live_outputs: Enum.sort(live_outputs),
      indicator?:
        busy == true and run.status == :running and text == "" and reasoning == "" and
          live_outputs == [] and not Enum.any?(turn, &running?/1)
    )
  end

  # A subagent's tab is its title (`sub:Fix the tests` is `Fix the tests`); one that ran more than once also counts
  # its attempts.
  defp tab_labels(conversations) do
    attempts = Enum.frequencies_by(conversations, &elem(&1, 1))

    {labels, _seen} =
      Enum.map_reduce(conversations, %{}, fn {conversation, role}, seen ->
        attempt = Map.get(seen, role, 0) + 1
        label = String.replace_prefix(role, "sub:", "")
        label = if attempts[role] > 1, do: "#{label} · attempt #{attempt}", else: label
        {{conversation, label}, Map.put(seen, role, attempt)}
      end)

    labels
  end

  defp tabs(run, conversations, ends) do
    for {conversation, label} <- tab_labels(conversations),
        do: {conversation, label, tab_state(run, conversations, ends, conversation)}
  end

  # The state of a conversation, as the tab's dot and title say it. The head follows the run. A subagent follows its
  # last message (what `Runs.conversation_ends/1` reads), but one that ended in an error has failed, and one that is
  # over (an earlier attempt, or the run is) is done whatever it ended with.
  defp tab_state(run, conversations, ends, conversation) do
    ended = ends[conversation]

    cond do
      head?(conversations, conversation) ->
        case run.status do
          :failed -> "failed"
          :completed -> "review"
          :merged -> "done"
          :waiting_for_input -> "waiting"
          _status -> "working"
        end

      ended == :error ->
        "failed"

      not latest_attempt?(conversations, conversation) or Run.terminal?(run) ->
        "done"

      ended in [nil, :working] ->
        "working"

      true ->
        "done"
    end
  end

  defp state_dot("working"), do: "bg-dot-blue"
  defp state_dot("waiting"), do: "bg-dot-orange"
  defp state_dot("done"), do: "bg-dot-green"
  defp state_dot("review"), do: "bg-primary"
  defp state_dot("failed"), do: "bg-dot-red"

  defp state_text("waiting"), do: "Waiting for input"
  defp state_text("review"), do: "In review"
  defp state_text(state), do: String.capitalize(state)

  # What a tab says when it is pointed at: its state, so the dot is not the only way to tell, and for a subagent the
  # model of its conversation once that is known. The head's model is in the details.
  defp tab_title(state, conversations, conversation, models) do
    model = if head?(conversations, conversation), do: nil, else: models[conversation]

    [state_text(state), model && model_text(model)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  # The model the conversation on show ran on: what the run was started with for the head agent, and what its
  # answers name for a subagent.
  defp model(run, conversations, selected, models) do
    if head?(conversations, selected),
      do: (run.models || %{})["head"],
      else: models[selected]
  end

  defp model_text(%{"variant" => variant} = model) when variant not in [nil, ""],
    do: "#{model_id(model)} · #{variant}"

  defp model_text(model), do: model_id(model)

  # An earlier attempt of a subtask is over, whatever its transcript ends with.
  defp latest_attempt?(conversations, conversation) do
    case List.keyfind(conversations, conversation, 0) do
      {_conversation, role} ->
        conversations |> Enum.filter(&(elem(&1, 1) == role)) |> List.last() |> elem(0) ==
          conversation

      nil ->
        true
    end
  end

  defp message_error(:pr_merged), do: "This pull request has been merged. The run is done."

  defp message_error(:pr_closed),
    do: "This pull request is closed. Reopen it before sending feedback."

  defp message_error(:concurrency_limit),
    do: "All agent slots are occupied. Try sending feedback when a slot is free."

  defp message_error(:workspace_unavailable),
    do: "The original workspace is unavailable; this run cannot be resumed."

  defp message_error(:empty_message), do: "Enter a message first."

  defp message_error(:not_continuable),
    do: "This run cannot go on: a later attempt exists, or it failed before the agent started."

  defp message_error(reason) when is_binary(reason), do: reason
  defp message_error(reason), do: "Could not send the message: #{Reason.text(reason)}"

  defp prompt_placeholder(:completed, _head?), do: "Send review feedback to the agent"
  defp prompt_placeholder(:running, true), do: "Message the agent"
  defp prompt_placeholder(:running, false), do: "Message the head agent"
  defp prompt_placeholder(:handing_off, _head?), do: "Handing off…"
  defp prompt_placeholder(_status, _head?), do: "Waiting for the agent to start…"

  defp head?(conversations, selected),
    do:
      match?({_conversation, "head"}, List.keyfind(conversations, selected, 0)) or selected == nil

  defp default_conversation(conversations) do
    case List.keyfind(conversations, "head", 1) || List.first(conversations) do
      {conversation, _role} -> conversation
      nil -> nil
    end
  end

  # A question id as part of a DOM id: Conductor's own are `end:<message id>`.
  defp dom_key(key), do: String.replace(to_string(key), ~r/[^A-Za-z0-9_-]/, "-")

  defp assign_questions(socket) do
    questions = Runs.list_questions(socket.assigns.run.id)
    open = Enum.filter(questions, &is_nil(&1.answered_at))

    assign(socket,
      open_questions: open,
      answer_form: to_form(%{}, as: :answer)
    )
  end
end
