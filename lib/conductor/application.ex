defmodule Conductor.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children =
      [
        Conductor.Repo,
        {Ecto.Migrator,
         repos: Application.fetch_env!(:conductor, :ecto_repos), skip: skip_migrations?()},
        {Phoenix.PubSub, name: Conductor.PubSub},
        # Before the workers, so Conductor's MCP server answers once opencode connects to it. Pages served while
        # the workers start get an error from the Coordinator until it runs.
        ConductorWeb.Endpoint
      ] ++ workers()

    Supervisor.start_link(children, strategy: :one_for_one, name: Conductor.Supervisor)
  end

  @doc """
  opencode and everything that talks to it, `rest_for_one`: when the opencode server exits, the runner, the
  Coordinator and the Poller restart after it; the runner resumes the interrupted sessions and the Coordinator
  reconciles against it. Tests run the runner against a stubbed API, without a server
  (`config :conductor, Conductor.OpenCode, server: false`).
  """
  def workers_spec do
    children =
      opencode_children() ++
        [
          {Task.Supervisor, name: Conductor.Jobs},
          Conductor.Coordinator,
          Conductor.Poller
        ]

    %{
      id: Conductor.Workers,
      type: :supervisor,
      start:
        {Supervisor, :start_link,
         [
           children,
           [strategy: :rest_for_one, max_restarts: 20, max_seconds: 60, name: Conductor.Workers]
         ]}
    }
  end

  defp opencode_children do
    server? = Keyword.get(Application.get_env(:conductor, Conductor.OpenCode, []), :server, true)
    if(server?, do: [Conductor.OpenCode.Server], else: []) ++ [Conductor.OpenCode.Runner]
  end

  defp workers do
    if Application.get_env(:conductor, :start_workers, true), do: [workers_spec()], else: []
  end

  # Releases migrate on start; in development `mix ecto.migrate` does.
  defp skip_migrations?, do: System.get_env("RELEASE_NAME") == nil
end
