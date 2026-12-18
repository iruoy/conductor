defmodule Conductor.OpenCode.Server do
  @moduledoc """
  Runs Conductor's own `opencode serve` as an Erlang Port, with configuration Conductor writes.

  The server gets its own config home (`<data>/xdg/opencode/opencode.jsonc`), database (`<data>/opencode.db`) and
  data, state and cache folders (`<data>/xdg-data`, `xdg-state`, `xdg-cache`: logs, snapshots, shell output,
  locks, plugin packages), and ignores project config, so neither the user's global opencode setup (MCP servers,
  skills) nor a client repository's `.opencode/` changes what the agent can do, and none of it mixes with the
  user's own opencode. Credentials are in the database: connect providers on `/config`.

  The config declares:

  - the `conductor` agent, every run's head (its model is set per session);
  - three subagents per open run, `cdr-<run>-low`, `-medium` and `-high`, on the models the run started with, so a
    change of settings never reaches a run under way (opencode picks a subagent's model from its agent, and reloads
    the config when the file changes);
  - the `conductor` MCP server Phoenix serves at `/mcp/opencode`, with `set_issue_status`;
  - only the coding tools, `subagent`, `question` and Conductor's MCP tool: no codemode `execute`, no `opencode_*`
    tools (worktrees, moving a session), no automations and no image or video generation.

  `put_run/2` and `drop_run/1` add and remove a run's subagents.
  """
  use GenServer
  require Logger

  alias Conductor.OpenCode.Client

  @complexities ~w(low medium high)

  @head_system """
  You are Conductor's autonomous software engineer. You work unattended on one GitHub issue in a git working tree.
  Work carefully and verify your changes. Nobody watches your output live; the only ways to reach a human are the
  question tool and your final message. End your final message with a line `DONE` when the issue is implemented and
  pushed, or `FAILED: <reason>` when you cannot complete it.
  """

  @subagent_system """
  You are a subagent of Conductor's autonomous software engineer. You implement exactly one subtask in a git working
  tree that other subagents may be editing at the same time. Touch only what your subtask needs. If the head
  assigned you this subtask, you may delegate independent parts to this run's agents. Give each a distinct scope,
  tell it to leave changes uncommitted, and check its results before committing the subtask together. Agents
  working on a delegated part cannot delegate again. When you need a decision you cannot make yourself, stop and
  answer with a line starting `NEEDS_INPUT:` followed by the question.
  Otherwise finish with a short summary of what you changed and how you verified it.
  """

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Declares a run's subagents like `put_run/2`, and waits until opencode has them for `directory`: it reads the config
  when it sees the file change, and a directory it has not served before only some time after the first request
  (until then it lists only the agents loaded so far, anomalyco/opencode#63192), so a prompt sent at once could find
  no subagents to give work to. After `timeout` ms it goes on without them: the head can still do the work itself.

  `models` is `%{"low" => ref, ...}`, a complexity falling back to high, then head.
  """
  def put_run(run_id, models, directory, timeout \\ 5_000) do
    put_runs([{run_id, models, directory}], timeout)
  end

  @doc "Declares several runs' subagents (`[{run_id, models, directory}]`), in one config write, and waits for them all."
  def put_runs(runs, timeout \\ 5_000) do
    with :ok <- call({:put_runs, Map.new(runs, fn {id, models, _dir} -> {id, models} end)}) do
      if GenServer.whereis(__MODULE__),
        do: await_subagents(for({id, _, dir} <- runs, do: {id, dir}), timeout),
        else: :ok

      :ok
    end
  end

  @doc false
  def await_subagents(runs, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    wait_for(runs, deadline)
  end

  # Each run's subagents in its directory; a directory is asked once for all its runs.
  defp wait_for(runs, deadline) do
    missing =
      runs
      |> Enum.group_by(fn {_id, dir} -> dir end, fn {id, _dir} -> id end)
      |> Enum.flat_map(fn {dir, ids} ->
        known =
          case Conductor.OpenCode.Client.agents(dir) do
            {:ok, agents} when is_list(agents) -> MapSet.new(agents, & &1["id"])
            _ -> MapSet.new()
          end

        for id <- ids,
            not Enum.all?(@complexities, &MapSet.member?(known, subagent(id, &1))),
            do: {id, dir}
      end)

    cond do
      missing == [] ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        ids = Enum.map(missing, &elem(&1, 0))

        Logger.warning(
          "opencode has not loaded the subagents of #{inspect(ids)} yet; going on without"
        )

        {:error, :timeout}

      true ->
        Process.sleep(100)
        wait_for(missing, deadline)
    end
  end

  @doc "Removes a settled run's subagents; `put_run/2` brings them back when the run goes on."
  def drop_run(run_id), do: call({:drop_run, run_id})

  # Tests run the runner against a stubbed API, without a server to configure.
  defp call(message) do
    if GenServer.whereis(__MODULE__), do: GenServer.call(__MODULE__, message), else: :ok
  end

  @doc "The name of a run's subagent for a complexity (`low`, `medium` or `high`)."
  def subagent(run_id, complexity) when complexity in @complexities,
    do: "cdr-#{run_id}-#{complexity}"

  @doc "The config document for the runs' models: `%{run_id => models}`."
  def config_document(runs) do
    subagents =
      for {run_id, models} <- runs, complexity <- @complexities, into: %{} do
        model = models[complexity] || models["high"] || models["head"]

        agent =
          %{
            # Not hidden: the `subagent` tool offers only visible subagents.
            mode: "subagent",
            description:
              "Implements one #{complexity}-complexity subtask of Conductor run #{run_id}.",
            system: @subagent_system,
            permissions: subagent_permissions(run_id)
          }
          |> put_model(model)

        {subagent(run_id, complexity), agent}
      end

    %{
      "$schema" => "https://opencode.ai/config.json",
      "agents" =>
        Map.put(subagents, "conductor", %{
          mode: "primary",
          description: "Conductor's head agent for one GitHub issue.",
          system: @head_system
        }),
      # The head delegates a sub-issue, and its agent can split the work once more.
      "experimental" => %{subagent_depth: 2},
      # Conductor owns worktrees and sessions. Disable the plugins that manage them, including 2.6's
      # cross-session prompts. Worktree removal checks `edit`, which our agents need (anomalyco/opencode#61121).
      "plugins" =>
        ~w(-opencode.tools -opencode.tool.cross-session -opencode.tool.session-interrupt -opencode.tool.session-search),
      # Unattended: nothing may wait for an approval nobody gives. Only a permission denies Code Mode's
      # `execute` tool, a `tool.use` policy cannot (anomalyco/opencode#56349).
      "permissions" => [
        %{action: "*", resource: "*", effect: "allow"},
        %{action: "execute", resource: "*", effect: "deny"},
        %{action: "opencode_*", resource: "*", effect: "deny"}
      ],
      # A run has no use for scheduled automations, which would outlive it, nor for paid image and video generation.
      "automations" => false,
      "policies" => [%{action: "tool.use", resource: "generate_*", effect: "deny"}],
      "mcp" => %{
        "servers" => %{
          "conductor" => %{
            type: "remote",
            url: mcp_url(),
            headers: %{"authorization" => "Bearer " <> mcp_token()},
            protocol: mcp_protocol(),
            codemode: false
          }
        }
      }
    }
  end

  # The server shares its agent catalog across concurrent runs. A child can only delegate to this run's
  # agents. OpenCode uses the last matching permission, and only the head can ask the human.
  defp subagent_permissions(run_id) do
    allowed =
      for complexity <- @complexities,
          do: %{action: "subagent", resource: subagent(run_id, complexity), effect: "allow"}

    [
      %{action: "question", resource: "*", effect: "deny"},
      %{action: "subagent", resource: "*", effect: "deny"}
      | allowed
    ]
  end

  # In config, an agent's model reference names the model `model` rather than `id`.
  defp put_model(agent, %{"providerID" => provider, "id" => id} = ref) do
    model = %{providerID: provider, model: id}

    model =
      if ref["variant"] in [nil, ""], do: model, else: Map.put(model, :variant, ref["variant"])

    Map.put(agent, :model, model)
  end

  defp put_model(agent, _ref), do: agent

  @doc "Stateless MCP revision for sharing the connection across worktrees."
  def mcp_protocol, do: "2026-07-28"

  @doc "The bearer token opencode presents to Conductor's MCP endpoint."
  def mcp_token, do: Keyword.fetch!(config(), :mcp_token)

  @doc """
  Where opencode reaches Conductor's MCP server: the endpoint's own listener on this machine, not its public URL,
  which may go through DNS, TLS and a proxy that asks for a login. `config :conductor, Conductor.OpenCode,
  mcp_url: _` sets another.
  """
  def mcp_url do
    Keyword.get(config(), :mcp_url) || listener_url() <> "/mcp/opencode"
  end

  defp listener_url do
    http = Application.get_env(:conductor, ConductorWeb.Endpoint, [])[:http] || []

    host =
      case http[:ip] do
        nil -> "127.0.0.1"
        # Listening everywhere: this machine's loopback reaches it.
        {0, 0, 0, 0} -> "127.0.0.1"
        {0, 0, 0, 0, 0, 0, 0, 0} -> "[::1]"
        {_, _, _, _} = ip -> to_string(:inet.ntoa(ip))
        ip -> "[#{:inet.ntoa(ip)}]"
      end

    "http://#{host}:#{http[:port] || 4000}"
  end

  def data_dir, do: Path.expand(Keyword.get(config(), :data_dir, "data/opencode"))
  defp config_path, do: Path.join([data_dir(), "xdg", "opencode", "opencode.jsonc"])

  # The config holds the MCP token: only the user Conductor runs as may read it. opencode watches the file and reads
  # it as it changes, so it is written beside it and renamed into place: a reload never sees half a file.
  defp write(runs) do
    path = config_path()
    tmp = path <> ".tmp"
    File.mkdir_p!(Path.dirname(path))
    File.write!(tmp, "")
    File.chmod!(tmp, 0o600)
    File.write!(tmp, JSON.encode!(config_document(runs)))
    File.rename!(tmp, path)
  end

  # opencode serve does not stop when its stdin closes, so it would outlive a Phoenix that stopped, or was killed,
  # and keep the port. This wrapper runs it and stops it when the port's stdin closes (whatever ended the VM) or
  # the wrapper is signalled, and exits with opencode's status. The watcher must not hold the port's output open, or
  # the port would not see opencode exit.
  @supervise """
  exec 3<&0
  "$@" </dev/null &
  pid=$!
  trap 'kill $pid 2>/dev/null' TERM INT
  (while read -r _ <&3; do :; done; kill $pid 2>/dev/null) >/dev/null 2>&1 &
  wait $pid
  """

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)
    config = config()
    write(%{})

    executable = Keyword.get(config, :executable, "opencode")

    path =
      System.find_executable(executable) || raise "opencode executable #{executable} not found"

    %URI{host: host, port: port} = URI.parse(Client.base_url())

    env = [
      {"XDG_CONFIG_HOME", Path.join(data_dir(), "xdg")},
      {"XDG_DATA_HOME", Path.join(data_dir(), "xdg-data")},
      {"XDG_STATE_HOME", Path.join(data_dir(), "xdg-state")},
      {"XDG_CACHE_HOME", Path.join(data_dir(), "xdg-cache")},
      {"OPENCODE_DB", Path.join(data_dir(), "opencode.db")},
      {"OPENCODE_PASSWORD", Client.password()},
      {"OPENCODE_DISABLE_PROJECT_CONFIG", "1"},
      {"OPENCODE_DISABLE_CLAUDE_CODE", "1"},
      {"OPENCODE_DISABLE_AUTOUPDATE", "1"}
    ]

    args = ["serve", "--hostname", host, "--port", Integer.to_string(port), "--print-logs"]

    port =
      Port.open({:spawn_executable, System.find_executable("sh")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:line, 65_536},
        args: ["-c", @supervise, "opencode", path | args],
        env: for({k, v} <- env, do: {to_charlist(k), to_charlist(v)}),
        cd: data_dir()
      ])

    with :ok <- wait_listening(port, System.monotonic_time(:millisecond) + 10_000),
         :ok <- wait_ready(port, 50) do
      {:ok, %{port: port, runs: %{}}}
    else
      {:error, reason} -> {:stop, {:opencode_not_ready, reason}}
    end
  end

  # This port's opencode says when it listens: until then, a server that answers on the address is another one
  # (that one may well take the same password).
  defp wait_listening(port, deadline) do
    receive do
      {^port, {:data, {_, line}}} ->
        log_line(line)
        if line =~ "listening on http", do: :ok, else: wait_listening(port, deadline)

      {^port, {:exit_status, status}} ->
        {:error, {:exited, status}}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> {:error, :timeout}
    end
  end

  # Ready when the server answers and this port's opencode is still running: an opencode that exited (as when
  # another server holds the port) is not waited for.
  defp wait_ready(_port, 0), do: {:error, :timeout}

  defp wait_ready(port, tries) do
    case Client.info() do
      {:ok, _} ->
        receive do
          {^port, {:exit_status, status}} -> {:error, {:exited, status}}
        after
          0 -> :ok
        end

      {:error, _} ->
        receive do
          {^port, {:exit_status, status}} -> {:error, {:exited, status}}
        after
          200 -> wait_ready(port, tries - 1)
        end
    end
  end

  defp log_line(line),
    do: if(line =~ ~r/level=(ERROR|WARN)/, do: Logger.warning("opencode: #{line}"))

  @impl true
  def handle_call({:put_runs, new}, _from, state) do
    runs = Map.merge(state.runs, new)
    if runs != state.runs, do: write(runs)
    {:reply, :ok, %{state | runs: runs}}
  end

  def handle_call({:drop_run, run_id}, _from, state) do
    runs = Map.delete(state.runs, run_id)
    if runs != state.runs, do: write(runs)
    {:reply, :ok, %{state | runs: runs}}
  end

  @impl true
  def handle_info({port, {:data, {_, line}}}, %{port: port} = state) do
    log_line(line)
    {:noreply, state}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    Logger.error("opencode exited with status #{status}")
    {:stop, {:opencode_exited, status}, state}
  end

  @impl true
  def terminate(_reason, %{port: port}) do
    # The wrapper stops opencode on this signal, as it does when the port closes.
    with {:os_pid, pid} <- Port.info(port, :os_pid),
         do: System.cmd("kill", [Integer.to_string(pid)])

    :ok
  catch
    _, _ -> :ok
  end

  defp config, do: Application.get_env(:conductor, Conductor.OpenCode, [])
end
