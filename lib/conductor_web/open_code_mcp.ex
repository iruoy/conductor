defmodule ConductorWeb.OpenCodeMCP do
  @moduledoc """
  The `conductor` MCP server the opencode runner's agents use: JSON-RPC over HTTP POST, answered as JSON.

  It has one tool, `set_issue_status`, which moves an issue of the run (or one of its sub-issues) to a status of the
  project, and closes it when that status is the done status. opencode names the calling session in
  `_meta["ai.opencode/sessionID"]`; the runner knows which run that session belongs to.
  """
  @behaviour Plug
  import Plug.Conn

  alias Conductor.{GitHub, Runs}
  alias Conductor.OpenCode.{Client, Runner, Server}

  # Discovery and the tool schema are identical in every worktree. Tool results are never cached.
  @catalog %{ttlMs: 3_600_000, cacheScope: "public"}
  @tool %{
    name: "set_issue_status",
    description:
      "Move the issue of this run or one of its subtasks to the project status with this name. Moving a subtask " <>
        "to the done status also closes its issue. Does nothing when it is already there.",
    inputSchema: %{
      type: "object",
      properties: %{
        number: %{type: "integer", description: "Issue number, without the #"},
        status: %{type: "string", description: "e.g. In progress, Done"}
      },
      required: ["number", "status"]
    }
  }

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{method: "POST"} = conn, _opts) do
    # The endpoint parses no bodies (the app has no forms outside LiveView), so this plug reads its own.
    # Only the local opencode process calls this endpoint. No browser origin is allowed.
    with [] <- get_req_header(conn, "origin"),
         true <- authorized?(conn) || :unauthorized,
         {:ok, body, conn} <- read_body(conn, length: 1_000_000),
         {:ok, request} <- JSON.decode(body) do
      rpc(conn, request)
    else
      [_ | _] -> send_resp(conn, 403, "")
      :unauthorized -> send_resp(conn, 401, "")
      _ -> send_resp(conn, 400, "")
    end
  end

  def call(conn, _opts), do: send_resp(conn, 405, "")

  defp authorized?(conn) do
    Plug.Crypto.secure_compare(
      List.first(get_req_header(conn, "authorization")) || "",
      "Bearer " <> Server.mcp_token()
    )
  end

  # OpenCode pools this server across worktrees. Each request carries its own protocol and session.
  defp rpc(conn, %{"jsonrpc" => "2.0", "method" => method, "id" => id} = request)
       when is_binary(method) and (is_integer(id) or is_binary(id)) do
    params = request["params"]

    with :ok <- validate_request(conn, method, params),
         {:ok, result} <- method(method, params) do
      info = %{name: "conductor", version: to_string(Application.spec(:conductor, :vsn))}

      result =
        Map.merge(result, %{
          resultType: "complete",
          _meta: %{"io.modelcontextprotocol/serverInfo" => info}
        })

      reply(conn, 200, %{jsonrpc: "2.0", id: id, result: result})
    else
      {:error, error} ->
        status = if error.code == -32601, do: 404, else: 400
        reply(conn, status, %{jsonrpc: "2.0", id: id, error: error})
    end
  end

  defp rpc(conn, _request),
    do:
      reply(conn, 400, %{
        jsonrpc: "2.0",
        id: nil,
        error: %{code: -32600, message: "Invalid request"}
      })

  defp reply(conn, status, body) do
    conn |> put_resp_content_type("application/json") |> send_resp(status, JSON.encode!(body))
  end

  defp validate_request(
         conn,
         method,
         %{
           "_meta" => %{
             "io.modelcontextprotocol/protocolVersion" => version,
             "io.modelcontextprotocol/clientCapabilities" => capabilities
           }
         } = params
       )
       when is_binary(version) and is_map(capabilities) do
    cond do
      get_req_header(conn, "mcp-protocol-version") != [version] or
        get_req_header(conn, "mcp-method") != [method] or
          (method == "tools/call" and get_req_header(conn, "mcp-name") != [params["name"]]) ->
        {:error, %{code: -32020, message: "MCP headers do not match request"}}

      version != Server.mcp_protocol() ->
        {:error,
         %{
           code: -32022,
           message: "Unsupported protocol version",
           data: %{supported: [Server.mcp_protocol()], requested: version}
         }}

      true ->
        :ok
    end
  end

  defp validate_request(_, _, _),
    do: {:error, %{code: -32602, message: "Missing MCP request metadata"}}

  defp method("server/discover", _params),
    do:
      {:ok,
       Map.merge(@catalog, %{
         supportedVersions: [Server.mcp_protocol()],
         capabilities: %{tools: %{}}
       })}

  defp method("ping", _params), do: {:ok, %{}}
  defp method("tools/list", _params), do: {:ok, Map.put(@catalog, :tools, [@tool])}

  defp method("tools/call", %{"name" => "set_issue_status"} = params) do
    session = get_in(params, ["_meta", "ai.opencode/sessionID"])
    # A call without arguments is still this tool's: it is told what is missing.
    args = if is_map(params["arguments"]), do: params["arguments"], else: %{}

    result =
      with run_id when is_binary(run_id) <-
             run_of(session) ||
               {:error, "This session does not belong to a Conductor run"},
           %{} = run <- Runs.get_run(run_id) || {:error, "Unknown run #{run_id}"},
           {:ok, number} <- integer(args["number"]),
           :ok <- in_run(run, number),
           {:ok, status} <- status(args["status"]) do
        set_issue_status(run, number, status)
      end

    case result do
      {:ok, text} ->
        {:ok, %{isError: false, content: [%{type: "text", text: text}]}}

      {:error, reason} ->
        {:ok, %{isError: true, content: [%{type: "text", text: Conductor.Reason.text(reason)}]}}
    end
  end

  defp method("tools/call", _params), do: {:error, %{code: -32602, message: "Unknown tool"}}
  defp method(_method, _params), do: {:error, %{code: -32601, message: "Method not found"}}

  defp set_issue_status(run, number, status) do
    project = run.project

    # A sub-issue outside the project has no status, but is still closed when done.
    with {:ok, change} <- GitHub.transition(project, number, status, missing: :skip) do
      moved =
        case change do
          :unchanged -> "##{number} is already #{status}"
          :not_in_project -> "##{number} is not in the project, so it has no status"
          :transitioned -> "##{number} moved to #{status}"
        end

      # The run's own issue is closed by its pull request, once that is merged.
      subtask? = number != GitHub.number(run.issue_key)

      if subtask? and String.downcase(status) == String.downcase(project.done_status || "") do
        with :ok <- GitHub.close_issue(project.repo, number),
             do: {:ok, moved <> "; ##{number} closed"}
      else
        {:ok, moved}
      end
    end
  end

  # The run a session works for. The runner learns of a subagent's session from an event it may not have handled
  # yet when the subagent's first call comes: a session it does not know is looked up, through its parents.
  defp run_of(session, hops \\ 3)
  defp run_of(session, _hops) when not is_binary(session), do: nil

  defp run_of(session, hops) do
    Runner.run_of_session(session) ||
      with true <- hops > 0,
           {:ok, %{"parentID" => parent}} when is_binary(parent) <- Client.get_session(session) do
        run_of(parent, hops - 1)
      else
        _ -> nil
      end
  end

  # Only the run's own issue and its sub-issues: the agent has no business with the rest of the project.
  defp in_run(run, number) do
    if Enum.any?(Conductor.Runs.Run.issues(run), &(&1["number"] == number)),
      do: :ok,
      else: {:error, "##{number} is not the issue of this run or one of its sub-issues"}
  end

  defp integer(n) when is_integer(n), do: {:ok, n}

  defp integer(n) when is_binary(n) do
    case Integer.parse(String.trim_leading(n, "#")) do
      {n, ""} -> {:ok, n}
      _ -> {:error, "number must be an issue number"}
    end
  end

  defp integer(_n), do: {:error, "number must be an issue number"}

  defp status(status) when is_binary(status), do: {:ok, status}
  defp status(_status), do: {:error, "status is required"}
end
