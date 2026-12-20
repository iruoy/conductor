defmodule Conductor.Fixtures do
  @moduledoc "Test data: config rows, runs, a local git remote, and GitHub stubs."
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [start_supervised!: 1]
  alias Conductor.{Config, Runs}

  def repo_fixture(attrs \\ %{}) do
    {:ok, repo} =
      attrs
      |> Enum.into(%{
        name: "shop-#{System.unique_integer([:positive])}",
        clone_url: "git@github.com:acme/shop.git",
        owner: "acme",
        slug: "shop",
        test_command: "mix test"
      })
      |> then(&Ash.create(Conductor.Config.Repository, &1))

    repo
  end

  def project_fixture(attrs \\ %{}) do
    repo = Map.get_lazy(attrs, :repo, fn -> repo_fixture() end)

    {:ok, project} =
      attrs
      |> Map.delete(:repo)
      |> Enum.into(%{
        project_owner: "acme",
        project_number: 1,
        runner_login: "conductor-bot",
        pickup_status: "Ready for AI",
        active_status: "In Progress",
        handoff_status: "Review",
        repo_id: repo.id
      })
      |> then(&Ash.create(Conductor.Config.Project, &1))

    Ash.load!(project, :repo)
  end

  def settings_fixture(attrs \\ %{}) do
    attrs =
      Enum.into(attrs, %{
        models: %{"head" => %{"providerID" => "faux", "id" => "faux-1"}},
        max_concurrent: 3
      })

    {:ok, settings} = Ash.update(Config.get_settings(), attrs)
    settings
  end

  @doc "The issue snapshot of the run key `key` (`shop-4` is issue `#4`)."
  def snapshot(key, summary \\ "Fix the thing", extra \\ %{}) do
    number = Conductor.GitHub.number(key)

    Map.merge(
      %{
        "key" => "##{number}",
        "number" => number,
        "summary" => summary,
        "type" => "Feature",
        "description" => "",
        "labels" => [],
        "item_id" => "item-#{number}",
        "subtasks" => []
      },
      extra
    )
  end

  def run_fixture(project, key, attrs \\ %{}) do
    {:ok, run} = Runs.create_run(project, key, attrs[:issue_snapshot] || snapshot(key))
    run = transition_run(run, Map.get(attrs, :status, :picked_up), attrs)
    {:ok, run} = Runs.set_workspace_path(run, Map.take(attrs, [:workspace_path]))
    {:ok, run} = Runs.set_branch(run, Map.take(attrs, [:branch]))
    run
  end

  def transition_run(run, status, attrs \\ %{}) do
    status = if is_binary(status), do: String.to_existing_atom(status), else: status

    actions =
      case status do
        :picked_up -> []
        :provisioning -> [:pump]
        :running -> [:pump, :provision_end]
        :waiting_for_input -> [:pump, :provision_end, :wait_for_input]
        :handing_off -> [:pump, :settle]
        :completed -> [:pump, :settle, :complete]
        :merged -> [:pump, :settle, :complete, :merge]
        :failed -> [:fail]
      end

    Enum.reduce(actions, run, fn action, run ->
      accepted = Ash.Resource.Info.action(Conductor.Runs.Run, action).accept
      {:ok, run} = apply(Runs, action, [run, Map.take(attrs, accepted)])
      run
    end)
  end

  @doc "A bare repository with `main` (and `staging` unless `staging: false`) to clone from."
  def git_remote(dir, opts \\ []) do
    remote = Path.join(dir, "remote.git")
    work = Path.join(dir, "seed")
    git!(dir, ["init", "--bare", "--initial-branch=main", remote])
    git!(dir, ["init", "--initial-branch=main", work])
    File.write!(Path.join(work, "README.md"), "hello\n")
    git!(work, ["add", "."])
    git!(work, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-m", "init"])
    git!(work, ["push", remote, "main"])

    if Keyword.get(opts, :staging, true) do
      git!(work, ["switch", "-c", "staging"])
      File.write!(Path.join(work, "STAGING.md"), "staging\n")
      git!(work, ["add", "."])
      git!(work, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-m", "staging"])
      git!(work, ["push", remote, "staging"])
    end

    remote
  end

  def git!(cd, args) do
    {output, status} = System.cmd("git", args, cd: cd, stderr_to_stdout: true)
    assert status == 0, "git #{Enum.join(args, " ")} failed: #{output}"
    String.trim(output)
  end

  @doc """
  GitHub stubs for repository `acme/shop` in project `acme/1`: the project holds `issues` (maps with `number` and
  `title`, optionally `priority`), every issue is in `status`, the account's only repository is `acme/shop` and its
  only project `acme/1`, every
  branch exists unless `branch_exists: false`, and every PR is created anew. Status changes are sent to the test as `{:github_status, item, option}`.
  The review query returns `status_changes` for the issue and `review` for its pull request.
  """
  def stub_github(opts \\ []) do
    test = self()
    issues = Keyword.get(opts, :issues, [])
    status = Keyword.get(opts, :status, "Ready for AI")
    branch_exists = Keyword.get(opts, :branch_exists, true)

    Req.Test.stub(Conductor.GitHub, fn conn ->
      case {conn.method, String.split(conn.request_path, "/", trim: true)} do
        {"POST", ["graphql"]} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          %{"query" => query, "variables" => variables} = JSON.decode!(body)
          issue = fn -> github_issue(find_issue(issues, variables["number"]), status) end

          data =
            cond do
              query =~ "query Meta" ->
                %{"repositoryOwner" => %{"projectV2" => github_project()}}

              query =~ "query Items" ->
                nodes =
                  for issue <- issues do
                    issue = github_issue(issue, status)
                    issue["projectItems"]["nodes"] |> hd() |> Map.put("content", issue)
                  end

                page = %{"pageInfo" => %{"hasNextPage" => false}, "nodes" => nodes}
                %{"repositoryOwner" => %{"projectV2" => %{"items" => page}}}

              query =~ "query Review" ->
                history = %{"nodes" => Keyword.get(opts, :status_changes, [])}

                issue =
                  issue.()
                  |> put_in(
                    ["projectItems", "nodes", Access.at(0), "status", "updatedAt"],
                    opts[:status_updated_at]
                  )
                  |> Map.put("timelineItems", history)

                %{
                  "repositoryOwner" => %{"projectV2" => github_project()},
                  "repository" => %{
                    "issue" => issue,
                    "pullRequest" => opts[:review]
                  }
                }

              query =~ "query Issue" or query =~ "query Item" ->
                %{"repository" => %{"issue" => issue.()}}

              query =~ "query Projects" ->
                project =
                  Map.merge(github_project(), %{
                    "number" => 1,
                    "title" => "Shop",
                    "closed" => false,
                    "owner" => %{"login" => "acme"}
                  })

                %{
                  "viewer" => %{
                    "login" => "conductor-bot",
                    "projectsV2" => %{"nodes" => []},
                    "organizations" => %{
                      "nodes" => [%{"projectsV2" => %{"nodes" => [project]}}]
                    }
                  }
                }

              query =~ "mutation ResolveReviewThread" ->
                send(test, {:github_resolve, variables["id"]})
                thread = %{"id" => variables["id"], "isResolved" => true}
                %{"resolveReviewThread" => %{"thread" => thread}}

              query =~ "mutation SetStatus" ->
                send(test, {:github_status, variables["item"], variables["option"]})
                %{"updateProjectV2ItemFieldValue" => %{"projectV2Item" => %{"id" => "x"}}}
            end

          Req.Test.json(conn, %{"data" => data})

        {"GET", ["user", "repos"]} ->
          Req.Test.json(conn, [
            %{
              "full_name" => "acme/shop",
              "name" => "shop",
              "owner" => %{"login" => "acme"},
              "ssh_url" => "git@github.com:acme/shop.git",
              "archived" => false
            }
          ])

        {"GET", ["repos", "acme", "shop", "branches" | _branch]} ->
          if branch_exists,
            do: Req.Test.json(conn, %{"name" => "branch"}),
            else: conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "Not Found"})

        {"GET", ["repos", "acme", "shop", "pulls", number]} ->
          Req.Test.json(conn, %{
            "state" => Keyword.get(opts, :pr_state, "open"),
            "merged" => Keyword.get(opts, :pr_merged, false),
            "html_url" => "https://github.com/acme/shop/pull/#{number}"
          })

        {"PUT", ["repos", "acme", "shop", "pulls", number, "merge"]} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test, {:github_merge, number, JSON.decode!(body)})
          {status, response} = Keyword.get(opts, :merge_result, {200, %{"merged" => true}})
          conn |> Plug.Conn.put_status(status) |> Req.Test.json(response)

        {"POST", ["repos", "acme", "shop", "issues", number, "comments"]} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test, {:github_comment, number, JSON.decode!(body)["body"]})
          {status, response} = Keyword.get(opts, :comment_result, {201, %{"id" => 1}})
          conn |> Plug.Conn.put_status(status) |> Req.Test.json(response)

        {"GET", ["repos", "acme", "shop", "pulls"]} ->
          Req.Test.json(conn, [])

        {"POST", ["repos", "acme", "shop", "pulls"]} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          branch = JSON.decode!(body)["head"]
          number = branch |> String.split("/") |> List.last()
          send(test, {:github_pr_created, number})
          Req.Test.json(conn, %{"html_url" => "https://github.com/acme/shop/pull/#{number}"})
      end
    end)
  end

  @doc "The project of `stub_github/1`: its Status and Priority fields."
  def github_project do
    statuses =
      for name <- ["Ready for AI", "In Progress", "Review", "Done"],
          do: %{"id" => "option:#{name}", "name" => name}

    %{
      "id" => "project-1",
      "status" => %{"id" => "status-field", "options" => statuses},
      "priority" => %{"options" => [%{"name" => "P0"}, %{"name" => "P1"}, %{"name" => "P2"}]}
    }
  end

  defp find_issue(issues, number) do
    default = %{"number" => number, "title" => "Issue #{number}"}
    Enum.find(issues, default, &(&1["number"] == number))
  end

  defp github_issue(issue, status) do
    item = %{
      "id" => "item-#{issue["number"]}",
      "project" => %{"id" => "project-1"},
      "status" => %{"name" => status},
      "size" => nil,
      "priority" => issue["priority"] && %{"name" => issue["priority"]}
    }

    %{
      "number" => issue["number"],
      "title" => issue["title"],
      "body" => nil,
      "state" => "OPEN",
      "repository" => %{"nameWithOwner" => "acme/shop"},
      "labels" => %{"nodes" => []},
      "assignees" => %{"nodes" => [%{"login" => "conductor-bot"}]},
      "blockedBy" => %{"nodes" => []},
      "subIssues" => %{"nodes" => []},
      "projectItems" => %{"nodes" => [item]}
    }
  end

  @doc """
  Starts the runner (against `Conductor.FakeOpenCode`), Jobs, Coordinator and Poller like the application does.
  Workspaces go to `dir`; GitHub stubs are shared with every process.
  """
  def start_workers(dir, fake_opts \\ []) do
    Application.put_env(:conductor, :workspace_root, Path.join(dir, "workspaces"))
    Conductor.FakeOpenCode.start(fake_opts)
    start_supervised!(Conductor.Application.workers_spec())

    # The Coordinator reconciles and pumps right after it starts; let it finish before the test inserts runs.
    _ = :sys.get_state(Conductor.Coordinator)
    :ok
  end

  @doc """
  Waits until the runner has the run. A run is `:running` before its provisioning job starts it, so a command for
  the run right after that update can reach the runner first.
  """
  def await_runner_run(run_id) do
    eventually(fn -> assert Map.has_key?(Conductor.OpenCode.Runner.runs(), run_id) end)
  end

  @doc "Retries `fun` until it stops raising, for state that settles in another OS process."
  def eventually(fun, timeout \\ 5_000) do
    fun.()
  rescue
    error in [ExUnit.AssertionError, MatchError] ->
      if timeout <= 0, do: reraise(error, __STACKTRACE__)
      Process.sleep(50)
      eventually(fun, timeout - 50)
  end
end
