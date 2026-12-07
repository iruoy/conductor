defmodule Conductor.OpenCode.Server do
  @moduledoc """
  Runs Conductor's own `opencode serve` as an Erlang Port, with configuration Conductor writes.

  The server gets its own config home (`<data>/xdg/opencode/opencode.jsonc`) and database (`<data>/opencode.db`)
  and ignores project config, so neither the user's global opencode setup (MCP servers, skills) nor a client
  repository's `.opencode/` changes what the agent can do. Credentials are opencode's own store: log in with
  `opencode auth login <provider>`.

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
  tree that other subagents may be editing at the same time: touch only what your subtask needs. When you need a
  decision you cannot make yourself, stop and answer with a line starting `NEEDS_INPUT:` followed by the question.
  Otherwise finish with a short summary of what you changed and how you verified it.
  """

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Declares a run's subagents on these models (`%{\"low\" => ref, ...}`, falling back to high, then head)."
  def put_run(run_id, models), do: call({:put_run, run_id, models})

  @doc """
  Declares a run's subagents like `put_run/2`, and waits until opencode has them for `directory`: it reads the config
  when it sees the file change, and a directory it has not served before only some time after the first request, so
  a prompt sent at once could find no subagents to give work to. After `timeout` ms it goes on without them.
  """
  def put_run(run_id, models, directory, timeout \\ 5_000) do
    with :ok <- put_run(run_id, models) do
      if GenServer.whereis(__MODULE__), do: await_subagents(run_id, directory, timeout), else: :ok
    end
  end

  @doc false
  def await_subagents(run_id, directory, timeout) do
    names = MapSet.new(@complexities, &subagent(run_id, &1))
    deadline = System.monotonic_time(:millisecond) + timeout
    await_subagents(names, directory, deadline, run_id)
  end

  defp await_subagents(names, directory, deadline, run_id) do
    known =
      case Conductor.OpenCode.Client.agents(directory) do
        {:ok, agents} when is_list(agents) -> MapSet.new(agents, & &1["id"])
        _ -> MapSet.new()
      end

    cond do
      MapSet.subset?(names, known) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        Logger.warning(
          "opencode has not loaded the subagents of #{run_id} yet; going on without waiting"
        )

        {:error, :timeout}

      true ->
        Process.sleep(100)
        await_subagents(names, directory, deadline, run_id)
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
            # Subagents neither delegate further nor ask the human themselves; the head does both.
            permissions: [
              %{action: "subagent", resource: "*", effect: "deny"},
              %{action: "question", resource: "*", effect: "deny"}
            ]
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
      # Unattended: nothing may wait for an approval nobody gives.
      # Codemode's `execute` tool offers opencode's own tools on top of the coding ones. Without `execute` they
      # become plain `opencode_*` tools (worktrees, moving a session), which only a permission turns off.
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
            url: ConductorWeb.Endpoint.url() <> "/mcp/opencode",
            headers: %{"authorization" => "Bearer " <> mcp_token()},
            codemode: false
          }
        }
      }
    }
  end

  # In config, an agent's model reference names the model `model` rather than `id`.
  defp put_model(agent, %{"providerID" => provider, "id" => id} = ref) do
    model = %{providerID: provider, model: id}

    model =
      if ref["variant"] in [nil, ""], do: model, else: Map.put(model, :variant, ref["variant"])

    Map.put(agent, :model, model)
  end

  defp put_model(agent, _ref), do: agent

  @doc "The bearer token opencode presents to Conductor's MCP endpoint."
  def mcp_token, do: Keyword.fetch!(config(), :mcp_token)

  def data_dir, do: Path.expand(Keyword.get(config(), :data_dir, "data/opencode"))
  defp config_path, do: Path.join([data_dir(), "xdg", "opencode", "opencode.jsonc"])

  # The config holds the MCP token: only the user Conductor runs as may read it.
  defp write(runs) do
    path = config_path()
    File.mkdir_p!(Path.dirname(path))
    unless File.exists?(path), do: File.touch!(path)
    File.chmod!(path, 0o600)
    File.write!(path, JSON.encode!(config_document(runs)))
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

    case wait_ready(50) do
      :ok -> {:ok, %{port: port, runs: %{}}}
      {:error, reason} -> {:stop, {:opencode_not_ready, reason}}
    end
  end

  defp wait_ready(0), do: {:error, :timeout}

  defp wait_ready(tries) do
    case Client.info() do
      {:ok, _} ->
        :ok

      {:error, _} ->
        Process.sleep(200)
        wait_ready(tries - 1)
    end
  end

  @impl true
  def handle_call({:put_run, run_id, models}, _from, state) do
    runs = Map.put(state.runs, run_id, models)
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
    if line =~ ~r/level=(ERROR|WARN)/, do: Logger.warning("opencode: #{line}")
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
