defmodule Conductor.FakeOpenCode do
  @moduledoc """
  A stand-in for the opencode server in tests: a `Req.Test` stub for `Conductor.OpenCode.Client` with sessions,
  messages, forms, inboxes and active executions, which sends `Conductor.OpenCode.Runner` the events a server
  would stream. Messages page by opencode's cursor (`order`, `limit`, `cursor` marking the last message read).

  A prompt steers its session like an agent would: `[fake:hang]` keeps it working, `[fake:ask]` opens a question
  form (`q0`, free text) and ends once it is answered, `[fake:fail]` ends with the agent's `FAILED: could not do it`,
  and anything else ends with `DONE`. `settle/3` ends a working run, and the state outlives a runner restart like
  the real server's does. `start/1` takes `sessions:` and `forms:` to begin with, as a server Phoenix finds
  running.
  """
  use Agent

  @doc "Starts the fake under the test supervisor and routes the client to it."
  def start(opts \\ []) do
    Req.Test.set_req_test_to_shared()
    ExUnit.Callbacks.start_supervised!({__MODULE__, opts})
    Req.Test.stub(Conductor.OpenCode, &plug/1)
    :ok
  end

  def start_link(opts) do
    Agent.start_link(
      fn ->
        %{
          sessions: Map.new(Keyword.get(opts, :sessions, []), &{&1["id"], &1}),
          messages: %{},
          forms: Keyword.get(opts, :forms, %{}),
          inbox: %{},
          active: MapSet.new(),
          requests: [],
          clock: 1_000,
          decisions: Keyword.get(opts, :decisions, {:error, 500}),
          # Decision requests answered "not found" first, as by an opencode that has not loaded the directory yet.
          decision_misses: Keyword.get(opts, :decision_misses, 0),
          # Plugin lists answered empty first, as by an opencode still loading them: until then the model list holds
          # only the first model, as opencode's lacks the providers that plugins add.
          plugin_misses: Keyword.get(opts, :plugin_misses, 0),
          models: Keyword.get(opts, :models, default_models()),
          integrations: default_integrations(),
          # OAuth sign-ins under way: attempt id => %{integration, status}.
          attempts: %{},
          sign_in_notice: nil,
          # How long a sign-in lasts, in milliseconds (opencode gives ten minutes).
          sign_in_ttl: Keyword.get(opts, :sign_in_ttl, 600_000)
        }
      end,
      name: __MODULE__
    )
  end

  @doc """
  Providers covering each kind of login: OpenRouter connected with a key, OpenAI with a key or a sign-in, Claude
  Agent through another tool's login, Azure with a key and a field first, and one read only from the environment.
  """
  def default_integrations do
    [
      %{
        "id" => "openrouter",
        "name" => "OpenRouter",
        "methods" => [%{"type" => "key"}, %{"type" => "env", "names" => ["OPENROUTER_API_KEY"]}],
        "connections" => [
          %{"type" => "credential", "id" => "cred_or", "label" => "API key", "method" => "key"}
        ]
      },
      %{
        "id" => "openai",
        "name" => "OpenAI",
        "methods" => [
          %{"type" => "key"},
          %{"type" => "env", "names" => ["OPENAI_API_KEY"]},
          %{"id" => "chatgpt", "type" => "oauth", "label" => "Sign in with ChatGPT"}
        ],
        "connections" => []
      },
      %{
        "id" => "claude-agent",
        "name" => "Claude Agent",
        "methods" => [
          %{"id" => "claude-login", "type" => "external", "label" => "Claude Code login"}
        ],
        "connections" => []
      },
      %{
        "id" => "azure",
        "name" => "Azure",
        "methods" => [
          %{
            "type" => "key",
            "form" => [
              %{
                "key" => "resourceName",
                "title" => "Azure resource name",
                "required" => true,
                "type" => "string"
              }
            ]
          }
        ],
        "connections" => []
      },
      %{
        "id" => "envonly",
        "name" => "Env Only",
        "methods" => [%{"type" => "env", "names" => ["ENVONLY_KEY"]}],
        "connections" => []
      }
    ]
  end

  @doc "Ends an OAuth sign-in under way as the provider would: `:complete` stores the login, or `{:failed, message}`."
  def finish_sign_in(attempt, :complete) do
    update(fn state ->
      %{integration: integration} = state.attempts[attempt]

      state
      |> put_in([:attempts, attempt, :status], "complete")
      |> add_connection(integration, "Signed in", "oauth")
    end)
  end

  def finish_sign_in(attempt, :unavailable),
    do: update(&put_in(&1, [:attempts, attempt, :status], "unavailable"))

  def finish_sign_in(attempt, {:failed, message}),
    do: update(&put_in(&1, [:attempts, attempt, :status], {"failed", message}))

  defp add_connection(state, integration, label, method) do
    id =
      "cred_#{map_size(state.attempts) + length(Enum.flat_map(state.integrations, & &1["connections"]))}"

    connection = %{"type" => "credential", "id" => id, "label" => label, "method" => method}

    update_in(state.integrations, fn integrations ->
      for i <- integrations do
        if i["id"] == integration,
          do: Map.update!(i, "connections", &(&1 ++ [connection])),
          else: i
      end
    end)
  end

  def default_models do
    [
      %{
        "id" => "faux-1",
        "modelID" => "faux-1",
        "providerID" => "faux",
        "name" => "Faux 1",
        "type" => "chat",
        "experimental" => %{"defaultVariant" => "low"},
        "variants" => [%{"id" => "low"}, %{"id" => "high"}]
      },
      %{
        "id" => "faux-2",
        "modelID" => "faux-2",
        "providerID" => "faux",
        "name" => "Faux 2",
        "type" => "chat",
        "variants" => []
      },
      %{
        "id" => "decider-1",
        "modelID" => "decider-1",
        "providerID" => "faux",
        "name" => "Faux Decider",
        "type" => "decision"
      }
    ]
  end

  def get(fun), do: Agent.get(__MODULE__, fun)
  def update(fun), do: Agent.update(__MODULE__, fun)

  @doc "The bodies (query parameters for a GET) of the requests made to `method path`, oldest first."
  def requests(method, path),
    do: get(&for({^method, ^path, body} <- Enum.reverse(&1.requests), do: body))

  @doc "The head session id of a run."
  def head(run_id), do: "ses_cdr" <> Base.encode16(run_id, case: :lower)

  def messages(session), do: get(&Map.get(&1.messages, session, []))
  def forms(session), do: get(&Map.get(&1.forms, session, []))

  @doc "Replaces a session's messages (oldest first)."
  def put_messages(session, messages), do: update(&put_in(&1, [:messages, session], messages))

  @doc "Replaces one message of a session, as a step still writing it would, and tells the runner."
  def put_message(session, message) do
    update(
      &update_in(&1, [:messages, session], fn list ->
        Enum.map(list, fn m -> if m["id"] == message["id"], do: message, else: m end)
      end)
    )

    emit(session, "session.step.ended", %{"sessionID" => session})
  end

  def put_forms(session, forms), do: update(&put_in(&1, [:forms, session], forms))

  @doc """
  Ends a run's head execution: `completed` with the agent's `DONE`, `failed` with an execution failure (the
  provider gave up) that the run can resume from.
  """
  def settle(run_id, outcome, reason \\ "it broke")
  def settle(run_id, "completed", _reason), do: finish(head(run_id), "All done.\n\nDONE")
  def settle(run_id, "failed", reason), do: fail(head(run_id), reason)

  @doc "Adds a child session to a run's head, as a background `subagent` call would."
  def add_subagent(run_id, sid, title), do: add_child(head(run_id), sid, title)

  def add_child(parent, sid, title) do
    session = get(& &1.sessions[parent])

    child = %{
      "id" => sid,
      "parentID" => parent,
      "title" => title,
      "location" => session["location"],
      "time" => %{"created" => tick()}
    }

    update(&put_in(&1.sessions[sid], child))
    emit(parent, "session.created", %{"sessionID" => sid, "parentID" => parent, "title" => title})
  end

  @doc "Appends messages to a session and tells the runner, as a step that wrote them would."
  def append(session, messages) do
    update(&update_in(&1, [:messages, session], fn list -> (list || []) ++ messages end))
    emit(session, "session.step.ended", %{"sessionID" => session})
  end

  @doc "Sends the runner an event of a session, as the server's one event stream would."
  def emit(_session, type, data) do
    case Process.whereis(Conductor.OpenCode.Runner) do
      nil -> :ok
      pid -> send(pid, {:opencode_event, %{"type" => type, "data" => data}})
    end

    :ok
  end

  # ─── Script ─────────────────────────────────────────────────────────────

  def user(id, text),
    do: %{"id" => id, "type" => "user", "text" => text, "time" => %{"created" => tick()}}

  def assistant(text, extra \\ %{}) do
    Map.merge(
      %{
        "id" => "msg_a#{System.unique_integer([:positive])}",
        "type" => "assistant",
        "agent" => "conductor",
        "model" => %{"providerID" => "faux", "id" => "faux-1"},
        "finish" => "stop",
        "time" => %{"created" => tick(), "completed" => tick()},
        "content" => [%{"type" => "text", "text" => text}]
      },
      extra
    )
  end

  def idle(outcome \\ "succeeded", extra \\ %{}) do
    Map.merge(
      %{
        "id" => "msg_i#{System.unique_integer([:positive])}",
        "type" => "idle",
        "outcome" => outcome,
        "time" => %{"created" => tick()}
      },
      extra
    )
  end

  defp tick do
    Agent.get_and_update(__MODULE__, &{&1.clock, %{&1 | clock: &1.clock + 1}})
  end

  defp start_execution(session) do
    update(&%{&1 | active: MapSet.put(&1.active, session)})
    emit(session, "session.execution.started", %{"sessionID" => session})
  end

  @doc "Ends a session's execution with an answer, as an agent that finished its work would."
  def finish(session, text) do
    append_quiet(session, [assistant(text), idle()])
    update(&%{&1 | active: MapSet.delete(&1.active, session)})
    emit(session, "session.execution.succeeded", %{"sessionID" => session})
  end

  defp fail(session, message) do
    error = %{"type" => "provider", "message" => message}

    append_quiet(session, [
      assistant("", %{"finish" => "error", "error" => error, "content" => []}),
      idle("failed", %{"error" => error})
    ])

    update(&%{&1 | active: MapSet.delete(&1.active, session)})
    emit(session, "session.execution.failed", %{"sessionID" => session})
  end

  defp append_quiet(session, messages),
    do: update(&update_in(&1, [:messages, session], fn list -> (list || []) ++ messages end))

  defp script(session, %{"resume" => true}),
    do: finish(session, "Picked up where I stopped.\n\nDONE")

  defp script(session, %{"delivery" => "steer"} = body) do
    item = inbox_item(session, body)
    update(&update_in(&1, [:inbox, session], fn inbox -> (inbox || []) ++ [item] end))
    emit(session, "session.inbox.enqueued", %{"sessionID" => session})
  end

  defp script(session, %{"text" => text} = body) do
    append_quiet(session, [user(body["id"], text)])
    start_execution(session)

    cond do
      text =~ "[fake:hang]" ->
        emit(session, "session.step.ended", %{"sessionID" => session})

      text =~ "[fake:ask]" ->
        form = %{
          "id" => "frm_#{System.unique_integer([:positive])}",
          "sessionID" => session,
          "fields" => [
            %{"key" => "q0", "type" => "text", "title" => "Which database should I use?"}
          ]
        }

        update(&update_in(&1, [:forms, session], fn forms -> (forms || []) ++ [form] end))
        emit(session, "form.created", %{"sessionID" => session, "form" => form})

      text =~ "[fake:fail]" ->
        finish(session, "I tried.\n\nFAILED: could not do it")

      true ->
        finish(session, "Implemented it.\n\nDONE")
    end
  end

  defp inbox_item(session, body),
    do: %{
      "id" => body["id"],
      "sessionID" => session,
      "type" => "user",
      "payload" => %{"text" => body["text"]},
      "delivery" => "steer",
      "time" => %{"created" => tick()}
    }

  # ─── HTTP ───────────────────────────────────────────────────────────────

  def plug(conn) do
    {:ok, raw, conn} = Plug.Conn.read_body(conn)
    body = if raw == "", do: nil, else: JSON.decode!(raw)
    conn = Plug.Conn.fetch_query_params(conn)
    body = if conn.method == "GET", do: conn.query_params, else: body
    update(&%{&1 | requests: [{conn.method, conn.request_path, body} | &1.requests]})
    respond(conn, conn.method, String.split(conn.request_path, "/", trim: true), body)
  end

  defp respond(conn, "GET", ["api", "info"], _), do: data(conn, %{"version" => "fake"})

  # Like opencode: chat models unless other `types` are asked for, repeating the parameter for each.
  defp respond(conn, "GET", ["api", "model"], _) do
    types =
      for {"types", type} <- URI.query_decoder(conn.query_string), do: type

    types = if types == [], do: ["chat"], else: types
    models = Enum.filter(get(& &1.models), &((&1["type"] || "chat") in types))
    data(conn, if(get(& &1.plugin_misses) > 0, do: Enum.take(models, 1), else: models))
  end

  defp respond(conn, "GET", ["api", "plugin"], _) do
    if get(& &1.plugin_misses) > 0 do
      update(&%{&1 | plugin_misses: &1.plugin_misses - 1})
      data(conn, [])
    else
      data(conn, [%{"id" => "faux.provider", "state" => %{"status" => "active"}}])
    end
  end

  defp respond(conn, "GET", ["api", "session"], params) do
    if fails?(:list_fails),
      do: unavailable(conn),
      else: page(conn, &sessions(&1["parentID"]), params, ["parentID"])
  end

  defp respond(conn, "GET", ["api", "agent"], _),
    do: data(conn, Enum.map(get(&Map.get(&1, :agents, [])), &%{"id" => &1, "name" => &1}))

  defp respond(conn, "GET", ["api", "session", "active"], _) do
    if fails?(:active_fails),
      do: unavailable(conn),
      else: data(conn, get(&Map.new(&1.active, fn sid -> {sid, %{"type" => "busy"}} end)))
  end

  defp respond(conn, "POST", ["api", "session"], body) do
    session = Map.put(body, "time", %{"created" => tick()})
    update(&update_in(&1.sessions, fn s -> Map.put_new(s, body["id"], session) end))
    data(conn, get(& &1.sessions[body["id"]]))
  end

  defp respond(conn, "GET", ["api", "session", sid], _) do
    case get(& &1.sessions[sid]) do
      nil -> not_found(conn)
      session -> data(conn, session)
    end
  end

  defp respond(conn, "PATCH", ["api", "session", sid], body) do
    if fails?(:update_fails) do
      unavailable(conn)
    else
      update(&update_in(&1.sessions[sid], fn s -> Map.merge(s || %{}, body) end))
      data(conn, get(& &1.sessions[sid]))
    end
  end

  defp respond(conn, "GET", ["api", "session", sid, "message"], params) do
    # `:messages_fail` fails every read; `:pages_fail` only the reads after a cursor that has new messages to give.
    new? = fn -> params["cursor"] && after_cursor(messages(sid), params["cursor"]) != [] end

    if fails?(:messages_fail) or (fails?(:pages_fail) and new?.()),
      do: unavailable(conn),
      else: message_page(conn, sid, params)
  end

  defp respond(conn, "GET", ["api", "session", sid, "message", id], _) do
    cond do
      fails?(:message_fails) ->
        unavailable(conn)

      message = Enum.find(messages(sid), &(&1["id"] == id)) ->
        data(conn, message)

      true ->
        not_found(conn)
    end
  end

  defp respond(conn, "GET", ["api", "session", sid, "form"], _) do
    if fails?(:forms_fail),
      do: unavailable(conn),
      else: data(conn, forms(sid))
  end

  defp respond(conn, "GET", ["api", "session", sid, "inbox"], _),
    do: data(conn, get(&Map.get(&1.inbox, sid, [])))

  defp respond(conn, "POST", ["api", "session", sid, "form", form, "reply"], _) do
    if Enum.any?(forms(sid), &(&1["id"] == form)) do
      update(
        &update_in(&1.forms[sid], fn forms -> Enum.reject(forms, fn f -> f["id"] == form end) end)
      )

      conn = data(conn, %{})
      finish(sid, "Used the answer.\n\nDONE")
      conn
    else
      not_found(conn)
    end
  end

  defp respond(conn, "POST", ["api", "session", sid, "prompt"], body) do
    if fails?(:prompt_fails),
      do: unavailable(conn),
      else: prompt(conn, sid, body)
  end

  defp respond(conn, "POST", ["api", "session", sid, "interrupt"], _) do
    if fails?(:interrupt_fails),
      do: unavailable(conn),
      else: interrupt(conn, sid)
  end

  # Like opencode, which finds models per directory, the fake knows none without one.
  defp respond(conn, "POST", ["api", "experimental", "generate", "decisions"], _) do
    miss? = get(& &1.decision_misses) > 0
    if miss?, do: update(&%{&1 | decision_misses: &1.decision_misses - 1})
    directory = conn.query_params["location"]["directory"]

    case if(directory && not miss?, do: get(& &1.decisions), else: {:error, 404}) do
      {:ok, reply} ->
        data(conn, reply)

      {:error, status} ->
        conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"error" => "failed"})
    end
  end

  defp respond(conn, "GET", ["api", "shell", _shell, "output"], _),
    do: data(conn, %{"output" => "", "cursor" => 0, "size" => 0, "truncated" => false})

  defp respond(conn, "GET", ["api", "integration"], _) do
    if fails?(:integrations_fail),
      do: unavailable(conn),
      else: data(conn, get(& &1.integrations))
  end

  # A key is refused when it is "bad", as a provider would refuse it.
  defp respond(conn, "POST", ["api", "integration", id, "connect", "key"], body) do
    if body["key"] == "bad" do
      conn |> Plug.Conn.put_status(400) |> Req.Test.json(%{"message" => "The key was refused"})
    else
      update(&add_connection(&1, id, "API key", "key"))
      data(conn, %{})
    end
  end

  defp respond(conn, "POST", ["api", "integration", id, "connect", "external"], _) do
    # opencode labels it with the provider's name.
    name =
      get(fn state -> Enum.find_value(state.integrations, &(&1["id"] == id && &1["name"])) end)

    update(&add_connection(&1, id, name, "external"))
    data(conn, %{})
  end

  defp respond(conn, "POST", ["api", "integration", id, "connect", "oauth"], _) do
    attempt = "att_#{tick()}"
    now = System.system_time(:millisecond)
    update(&put_in(&1, [:attempts, attempt], %{integration: id, status: "pending"}))

    data(conn, %{
      "attemptID" => attempt,
      "url" => "https://auth.example.test/device",
      "instructions" => "Enter code WXYZ-1234",
      "notice" => get(& &1.sign_in_notice),
      "mode" => "auto",
      "paste" => true,
      "time" => %{"created" => now, "expires" => now + get(& &1.sign_in_ttl)}
    })
  end

  defp respond(conn, "GET", ["api", "integration", _id, "connect", "oauth", attempt], _) do
    case get(& &1.attempts[attempt]) do
      %{status: {"failed", message}} -> data(conn, %{"status" => "failed", "message" => message})
      # opencode could not be asked (restarting, overloaded).
      %{status: "unavailable"} -> Plug.Conn.send_resp(conn, 503, "unavailable")
      %{status: status} -> data(conn, %{"status" => status})
      nil -> not_found(conn)
    end
  end

  # A pasted address finishes the sign-in when it is "good".
  defp respond(
         conn,
         "POST",
         ["api", "integration", _id, "connect", "oauth", attempt, "complete"],
         body
       ) do
    if body["code"] == "good" do
      finish_sign_in(attempt, :complete)
      data(conn, %{})
    else
      conn |> Plug.Conn.put_status(400) |> Req.Test.json(%{"message" => "That code is not valid"})
    end
  end

  defp respond(conn, "DELETE", ["api", "integration", _id, "connect", "oauth", attempt], _) do
    update(&%{&1 | attempts: Map.delete(&1.attempts, attempt)})
    data(conn, %{})
  end

  defp respond(conn, "DELETE", ["api", "credential", credential], _) do
    update(fn state ->
      update_in(state.integrations, fn integrations ->
        for i <- integrations,
            do: Map.update!(i, "connections", &Enum.reject(&1, fn c -> c["id"] == credential end))
      end)
    end)

    data(conn, %{})
  end

  defp respond(conn, _method, _path, _body), do: not_found(conn)

  # One page of a session's messages, by opencode's cursor rules.
  defp unavailable(conn),
    do: conn |> Plug.Conn.put_status(503) |> Req.Test.json(%{"error" => "unavailable"})

  # A switch a test turns on to make a route fail.
  defp fails?(key), do: get(&Map.get(&1, key, false))

  defp message_page(conn, sid, params), do: page(conn, fn _ -> messages(sid) end, params)

  # A page of a list (oldest first), as opencode pages its lists: `order`, `limit` and the `filters` named, then
  # the `cursor.next` of the page before, which carries the order and the filters on. `list` gives the list for
  # the filters.
  defp page(conn, list, params, filters \\ []) do
    query =
      case params["cursor"] do
        nil -> Map.merge(%{"order" => params["order"] || "desc"}, Map.take(params, filters))
        cursor -> cursor |> decode_cursor() |> Map.delete("id")
      end

    page =
      list.(query)
      |> after_cursor(params["cursor"], query["order"])
      # `:page_cap` hands out fewer items a page than asked for, as a server with a lower maximum would.
      |> Enum.take(
        min(String.to_integer(params["limit"] || "50"), get(&Map.get(&1, :page_cap, 1_000)))
      )

    next =
      case List.last(page) do
        nil -> nil
        last -> Base.url_encode64(JSON.encode!(Map.put(query, "id", last["id"])))
      end

    Req.Test.json(conn, %{"data" => page, "cursor" => %{"previous" => nil, "next" => next}})
  end

  # The items of `all` (oldest first) after a cursor, in the cursor's order (`order` without one).
  defp after_cursor(all, cursor, order \\ nil)
  defp after_cursor(all, nil, order), do: if(order == "asc", do: all, else: Enum.reverse(all))

  defp after_cursor(all, cursor, _order) do
    %{"order" => order, "id" => id} = decode_cursor(cursor)

    all
    |> after_cursor(nil, order)
    |> Enum.drop_while(&(&1["id"] != id))
    |> Enum.drop(1)
  end

  defp decode_cursor(cursor), do: cursor |> Base.url_decode64!() |> JSON.decode!()

  defp interrupt(conn, sid) do
    conn = data(conn, %{"interrupted" => true})

    if get(&MapSet.member?(&1.active, sid)) do
      append_quiet(sid, [idle("interrupted")])
      update(&%{&1 | active: MapSet.delete(&1.active, sid)})
      emit(sid, "session.execution.interrupted", %{"sessionID" => sid})
    end

    conn
  end

  # Like opencode, a prompt with the id of a message the session has is a no-op.
  defp prompt(conn, sid, body) do
    conn = data(conn, Map.put(body, "sessionID", sid))

    unless body["id"] && Enum.any?(messages(sid), &(&1["id"] == body["id"])),
      do: script(sid, body)

    conn
  end

  # Every session, or a parent's children.
  defp sessions(parent) do
    get(fn state ->
      state.sessions
      |> Map.values()
      |> Enum.filter(&(is_nil(parent) or &1["parentID"] == parent))
      |> Enum.sort_by(& &1["id"])
    end)
  end

  defp not_found(conn),
    do: conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "not found"})

  defp data(conn, data), do: Req.Test.json(conn, %{"data" => data})
end
