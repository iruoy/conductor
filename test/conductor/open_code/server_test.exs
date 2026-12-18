defmodule Conductor.OpenCode.ServerTest do
  # The fake opencode is shared with every process.
  use ExUnit.Case, async: false
  alias Conductor.OpenCode.Server

  test "declares each open run's subagents on its own models, visible to the subagent tool" do
    models = %{
      "head" => %{"providerID" => "faux", "id" => "head-1"},
      "low" => %{"providerID" => "faux", "id" => "low-1", "variant" => "high"}
    }

    agents = Server.config_document(%{"shop-1-1" => models})["agents"]

    assert %{mode: "subagent", model: %{providerID: "faux", model: "low-1", variant: "high"}} =
             agents["cdr-shop-1-1-low"]

    # Medium and high fall back to the head model; a hidden agent would not be offered.
    assert agents["cdr-shop-1-1-high"].model == %{providerID: "faux", model: "head-1"}
    refute Enum.any?(agents, fn {_name, agent} -> Map.get(agent, :hidden) end)
    assert %{mode: "primary"} = agents["conductor"]
  end

  test "a subagent may delegate once more to the same run's agents" do
    document = Server.config_document(%{"shop-1-1" => %{}, "shop-2-1" => %{}})
    assert document["experimental"].subagent_depth == 2
    permissions = document["agents"]["cdr-shop-1-1-high"].permissions
    assert %{action: "question", resource: "*", effect: "deny"} in permissions

    assert [
             %{resource: "*", effect: "deny"},
             %{resource: "cdr-shop-1-1-low", effect: "allow"},
             %{resource: "cdr-shop-1-1-medium", effect: "allow"},
             %{resource: "cdr-shop-1-1-high", effect: "allow"}
           ] = Enum.filter(permissions, &(&1.action == "subagent"))
  end

  test "keeps opencode's own tools, automations and paid generation away from the agent" do
    document = Server.config_document(%{})

    for action <- ~w(execute opencode_*),
        do: assert(%{action: action, resource: "*", effect: "deny"} in document["permissions"])

    assert document["automations"] == false

    for plugin <-
          ~w(opencode.tools opencode.tool.cross-session opencode.tool.session-interrupt opencode.tool.session-search),
        do: assert(("-" <> plugin) in document["plugins"])

    assert %{action: "tool.use", resource: "generate_*", effect: "deny"} in document["policies"]
  end

  test "points opencode at Conductor's MCP server on this machine, not at its public URL" do
    endpoint = Application.get_env(:conductor, ConductorWeb.Endpoint)
    on_exit(fn -> Application.put_env(:conductor, ConductorWeb.Endpoint, endpoint) end)

    server = Server.config_document(%{})["mcp"]["servers"]["conductor"]
    assert server.url == "http://127.0.0.1:#{endpoint[:http][:port]}/mcp/opencode"
    assert server.protocol == "2026-07-28"

    # A release listens everywhere behind its public host; opencode still goes through the loopback.
    Application.put_env(
      :conductor,
      ConductorWeb.Endpoint,
      Keyword.merge(endpoint,
        url: [host: "conductor.example.com", port: 443, scheme: "https"],
        http: [ip: {0, 0, 0, 0, 0, 0, 0, 0}, port: 4100]
      )
    )

    assert Server.mcp_url() == "http://[::1]:4100/mcp/opencode"
  end

  describe "waiting for a run's subagents" do
    setup do
      Conductor.FakeOpenCode.start()
      :ok
    end

    test "returns once opencode has them for the directory" do
      names = for c <- ~w(low medium high), do: Server.subagent("shop-1-1", c)
      Conductor.FakeOpenCode.update(&Map.put(&1, :agents, ["build" | names]))
      assert :ok = Server.await_subagents([{"shop-1-1", "/tmp/shop"}], 1_000)
    end

    test "waits for several runs at once" do
      names =
        for id <- ~w(shop-1-1 shop-2-1), c <- ~w(low medium high), do: Server.subagent(id, c)

      Conductor.FakeOpenCode.update(&Map.put(&1, :agents, names))
      assert :ok = Server.await_subagents([{"shop-1-1", "/tmp/a"}, {"shop-2-1", "/tmp/b"}], 1_000)

      started = System.monotonic_time(:millisecond)

      assert {:error, :timeout} =
               Server.await_subagents([{"shop-1-1", "/tmp/a"}, {"shop-3-1", "/tmp/b"}], 300)

      assert System.monotonic_time(:millisecond) - started < 1_000
    end

    test "gives up after the timeout when opencode does not have them" do
      Conductor.FakeOpenCode.update(&Map.put(&1, :agents, [Server.subagent("shop-1-1", "low")]))
      assert {:error, :timeout} = Server.await_subagents([{"shop-1-1", "/tmp/shop"}], 300)
    end
  end
end
