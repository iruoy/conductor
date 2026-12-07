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

  test "keeps opencode's own tools, automations and paid generation away from the agent" do
    document = Server.config_document(%{})

    for action <- ~w(execute opencode_*),
        do: assert(%{action: action, resource: "*", effect: "deny"} in document["permissions"])

    assert document["automations"] == false
    assert %{action: "tool.use", resource: "generate_*", effect: "deny"} in document["policies"]
  end

  describe "waiting for a run's subagents" do
    setup do
      Conductor.FakeOpenCode.start()
      :ok
    end

    test "returns once opencode has them for the directory" do
      names = for c <- ~w(low medium high), do: Server.subagent("shop-1-1", c)
      Conductor.FakeOpenCode.update(&Map.put(&1, :agents, ["build" | names]))
      assert :ok = Server.await_subagents("shop-1-1", "/tmp/shop", 1_000)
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
      assert {:error, :timeout} = Server.await_subagents("shop-1-1", "/tmp/shop", 300)
    end
  end
end
