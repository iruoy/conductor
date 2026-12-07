defmodule Conductor.ClassificationTest do
  use Conductor.DataCase, async: false
  import Conductor.Fixtures
  alias Conductor.{Classification, Runs}

  @model %{"providerID" => "test", "id" => "decider"}

  setup do
    previous = Application.get_env(:conductor, Classification)
    Application.put_env(:conductor, Classification, model: @model)
    on_exit(fn -> Application.put_env(:conductor, Classification, previous || []) end)
  end

  test "asks a decision model about unsized issues, once, without changing Size routing or models" do
    project = project_fixture()

    issue =
      snapshot("shop-1", "Root", %{"subtasks" => [snapshot("shop-2", "Child", %{"size" => "S"})]})

    {:ok, run} = Runs.create_run(project, "shop-1", issue)

    answer = %{
      "type" => "choice",
      "name" => "#1",
      "choice" => "low",
      "confidence" => 0.8,
      "probabilities" => [%{"value" => "low", "probability" => 0.8}]
    }

    assert {:ok, _} =
             Classification.persist(run, fn request ->
               assert request.model == @model
               assert [%{type: "choice", name: "#1", choices: choices}] = request.questions
               assert Enum.map(choices, & &1.value) == ~w(low medium high)
               assert [_, %{type: "json", value: %{"subtasks" => [child]}}] = request.input
               refute Map.has_key?(child, "size")
               {:ok, %{"answers" => [answer]}}
             end)

    saved = Runs.get_run!(run.id)

    assert %{
             "status" => "suggested",
             "complexity" => "low",
             "confidence" => 0.8,
             "provider" => "test",
             "model" => "decider"
           } = saved.classifications["#1"]

    assert saved.classifications["#2"]["status"] == "explicit"
    assert saved.classifications["#2"]["complexity"] == "low"
    assert saved.models == run.models
    assert :ok = Classification.persist(saved, fn _ -> flunk("must not reclassify") end)
  end

  test "asks opencode in Conductor's own directory, where it knows the providers' models" do
    Conductor.FakeOpenCode.start(
      decisions:
        {:ok,
         %{
           "answers" => [
             %{"type" => "choice", "name" => "#1", "choice" => "medium", "confidence" => 0.6}
           ]
         }}
    )

    {:ok, run} = Runs.create_run(project_fixture(), "shop-1", snapshot("shop-1", "Root"))
    assert {:ok, _} = Classification.persist(run)

    assert %{"status" => "suggested", "complexity" => "medium"} =
             Runs.get_run!(run.id).classifications["#1"]
  end

  test "hides the parent's Size too when it asks about a subtask" do
    issue =
      snapshot("shop-1", "Root", %{
        "size" => "L",
        "subtasks" => [snapshot("shop-2", "Child")]
      })

    {:ok, run} = Runs.create_run(project_fixture(), "shop-1", issue)

    assert {:ok, _} =
             Classification.persist(run, fn request ->
               assert [%{name: "#2"}] = request.questions
               assert [_, %{type: "json", value: value}] = request.input
               refute Map.has_key?(value, "size")
               {:error, :offline}
             end)

    assert Runs.get_run!(run.id).classifications["#1"]["status"] == "explicit"
  end

  test "errors, crashes, malformed answers and a missing model persist safe fallback" do
    project = project_fixture()

    callbacks = [
      fn _ -> {:error, :offline} end,
      fn _ -> exit(:timeout) end,
      fn _ -> raise "broken" end,
      fn _ ->
        {:ok, %{"answers" => [%{"name" => "#1", "type" => "error", "reason" => "refusal"}]}}
      end,
      fn _ -> {:ok, %{"nope" => 1}} end,
      # A choice without a confidence, and answers that are no list.
      fn _ ->
        {:ok, %{"answers" => [%{"name" => "#1", "type" => "choice", "choice" => "low"}]}}
      end,
      fn _ -> {:ok, %{"answers" => %{"#1" => %{"choice" => "low"}}}} end
    ]

    for {call, index} <- Enum.with_index(callbacks) do
      {:ok, run} = Runs.create_run(project, "shop-#{index}", snapshot("shop-1"))
      assert {:ok, _} = Classification.persist(run, call)
      saved = Runs.get_run!(run.id)
      assert saved.classifications["#1"]["status"] == "fallback"
      assert saved.classifications["#1"]["complexity"] == "high"
    end

    Application.put_env(:conductor, Classification, [])
    {:ok, run} = Runs.create_run(project, "shop-9", snapshot("shop-9"))
    assert {:ok, _} = Classification.persist(run, fn _ -> flunk("disabled") end)
    assert Runs.get_run!(run.id).classifications["#9"]["reason"] =~ "disabled"
  end
end
