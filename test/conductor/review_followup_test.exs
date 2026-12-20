defmodule Conductor.ReviewFollowupTest do
  use Conductor.DataCase, async: false
  import Conductor.Fixtures
  alias Conductor.{Coordinator, Poller, Runs}
  alias Conductor.FakeOpenCode, as: Fake

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    project = project_fixture(%{repo: repo_fixture(%{clone_url: git_remote(dir)})})
    settings_fixture()
    stub_github()
    start_workers(dir)
    Runs.subscribe()
    %{project: project}
  end

  defp completed_run(project, number) do
    key = "shop-#{number}"
    {:ok, run} = Coordinator.enqueue(project, key, snapshot(key))
    assert_receive {:run_updated, %{id: id, status: :completed}}, 10_000
    assert id == run.id
    Runs.get_run!(id)
  end

  # GitHub can report its own project bot as the actor with wasAutomated set to false.
  @reversal %{
    "project" => %{"id" => "project-1"},
    "actor" => %{"login" => "github-project-automation"},
    "wasAutomated" => false,
    "previousStatus" => "Review",
    "status" => "In Progress"
  }

  test "the next poll repairs a project workflow undoing the hand-off after the PR opens", %{
    project: project
  } do
    run = completed_run(project, 77)
    assert_received {:github_status, "item-77", "option:In Progress"}
    assert_received {:github_status, "item-77", "option:Review"}

    other_project = %{@reversal | "project" => %{"id" => "other"}, "status" => "Done"}
    stub_github(status: "In Progress", status_changes: [@reversal, other_project])
    assert :ok = Poller.poll()
    assert_received {:github_status, "item-77", "option:Review"}
    assert Runs.get_run!(run.id).status == :completed

    stub_github(status: "Review", status_changes: [@reversal])
    assert :ok = Poller.poll()
    refute_received {:github_status, _, _}
  end

  test "review sync leaves manual moves, unrelated statuses and closed PRs alone", %{
    project: project
  } do
    run =
      run_fixture(project, "shop-78", %{
        status: :completed,
        pr_url: "https://github.com/acme/shop/pull/78"
      })

    manual = %{@reversal | "actor" => %{"login" => "reviewer"}}
    other_project = %{@reversal | "project" => %{"id" => "other"}}

    for opts <- [
          [status_changes: [@reversal, manual]],
          [status_changes: [other_project]],
          [status_changes: [%{@reversal | "previousStatus" => "Ready for AI"}]],
          [status_changes: [@reversal], status: "Done"],
          [status_changes: [@reversal], pr_state: "closed"],
          [status_changes: []]
        ] do
      stub_github(Keyword.put_new(opts, :status, "In Progress"))
      assert {:ok, %{status: :completed}} = Coordinator.sync_review(run.id)
      refute_received {:github_status, _, _}
    end
  end

  test "a board read failure leaves the review available for the next poll", %{project: project} do
    run =
      run_fixture(project, "shop-79", %{
        status: :completed,
        pr_url: "https://github.com/acme/shop/pull/79"
      })

    Req.Test.stub(Conductor.GitHub, fn
      %{method: "GET"} = conn -> Req.Test.json(conn, %{"state" => "open", "merged" => false})
      conn -> Req.Test.json(conn, %{"errors" => [%{"message" => "Unavailable"}]})
    end)

    assert {:error, "GitHub: Unavailable"} = Coordinator.sync_review(run.id)
    assert Runs.get_run!(run.id).status == :completed

    workflow = %{@reversal | "actor" => nil, "wasAutomated" => true}
    stub_github(status: "In Progress", status_changes: [workflow])
    assert :ok = Poller.poll()
    assert_received {:github_status, "item-79", "option:Review"}
  end

  test "feedback reuses the run, workspace, branch, conversation and PR", %{project: project} do
    run = completed_run(project, 71)
    assert_receive {:github_pr_created, "71"}
    assert Runs.active_count() == 0
    assert {:error, :already_open} = Coordinator.enqueue(project, "shop-71", snapshot("shop-71"))

    assert {:ok, id} = Coordinator.message(run.id, "Please address the review [fake:hang]")
    resumed = Runs.get_run!(run.id)
    assert resumed.status == :running
    assert resumed.workspace_path == run.workspace_path
    assert resumed.branch == run.branch
    assert resumed.pr_url == run.pr_url
    assert resumed.models == run.models
    assert resumed.attempt == 1
    assert Runs.active_count() == 1
    assert_receive {:github_status, "item-71", "option:In Progress"}

    eventually(fn ->
      assert Enum.any?(Runs.list_events(run.id, Fake.head(run.id)), &(&1.entry == id))
    end)

    Fake.settle(run.id, "completed")
    assert_receive {:run_updated, %{id: "shop-71-1", status: :completed}}, 5_000
    assert Runs.get_run!(run.id).pr_url == run.pr_url
    refute_receive {:github_pr_created, _}
    assert Runs.other_attempts(run) == []
  end

  test "polling confirms a real merge, moves the board to Done and rejects feedback", %{
    project: project
  } do
    run = completed_run(project, 72)
    stub_github(pr_state: "closed", pr_merged: true)
    assert :ok = Poller.poll()
    assert Runs.get_run!(run.id).status == :merged
    assert_receive {:github_status, "item-72", "option:Done"}
    assert {:error, :not_messageable} = Coordinator.message(run.id, "Too late")
    assert List.last(Runs.status_history(run.id)).status == :merged
    assert Runs.open_issue_keys([run.issue_key]) == []
  end

  test "a merge between polls is checked before accepting feedback, even if the board fails", %{
    project: project
  } do
    run = completed_run(project, 73)

    Req.Test.stub(Conductor.GitHub, fn conn ->
      if conn.method == "GET" do
        Req.Test.json(conn, %{"state" => "closed", "merged" => true})
      else
        conn |> Plug.Conn.put_status(403) |> Req.Test.json(%{"message" => "Forbidden"})
      end
    end)

    assert {:error, :pr_merged} = Coordinator.message(run.id, "Too late")
    assert Runs.get_run!(run.id).status == :merged
  end

  test "closed PRs and API failures do not restart the runner", %{project: project} do
    run = completed_run(project, 74)
    stub_github(pr_state: "closed")
    assert {:error, :pr_closed} = Coordinator.message(run.id, "Feedback")
    assert Runs.get_run!(run.id).status == :completed

    Req.Test.stub(Conductor.GitHub, fn conn ->
      conn |> Plug.Conn.put_status(403) |> Req.Test.json(%{"message" => "Forbidden"})
    end)

    assert {:error, _} = Coordinator.message(run.id, "Feedback")
    assert Runs.get_run!(run.id).status == :completed
  end

  test "review feedback respects concurrency and requires the original workspace", %{
    project: project
  } do
    run = completed_run(project, 75)
    settings_fixture(%{max_concurrent: 0})
    assert {:error, :concurrency_limit} = Coordinator.message(run.id, "Feedback")
    settings_fixture()
    File.rm_rf!(run.workspace_path)
    assert {:error, :workspace_unavailable} = Coordinator.message(run.id, "Feedback")
    assert {:error, :empty_message} = Coordinator.message(run.id, "  ")
    assert Runs.get_run!(run.id).status == :completed
  end

  test "a runner rejection returns the run to review", %{project: project, tmp_dir: dir} do
    run =
      run_fixture(project, "shop-76", %{
        status: :completed,
        workspace_path: dir,
        pr_url: "https://github.com/acme/shop/pull/76"
      })

    assert {:error, _} = Coordinator.message(run.id, "Feedback")
    assert Runs.get_run!(run.id).status == :completed
    assert List.last(Runs.status_history(run.id)).status == :completed
  end
end
