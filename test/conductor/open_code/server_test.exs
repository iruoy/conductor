defmodule Conductor.OpenCode.ServerTest do
  use ExUnit.Case, async: true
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
end
