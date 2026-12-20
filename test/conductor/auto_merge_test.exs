defmodule Conductor.AutoMergeTest do
  use Conductor.DataCase, async: false
  import Conductor.Fixtures
  alias Conductor.{Coordinator, Poller, Runs}
  alias Conductor.GitHub.AutoMerge

  @sha "59c51d000ac7cb88cf2b122126da122ea1d62219"
  @codex %{"__typename" => "Bot", "login" => "chatgpt-codex-connector"}
  @clean %{
    "commit_sha" => @sha,
    "status" => "completed",
    "has_any_findings" => false,
    "has_unresolved_findings" => false
  }
  @unused Map.new(@clean, fn {key, _} -> {key, nil} end)
  @empty %{"nodes" => [], "pageInfo" => %{"hasNextPage" => false}}

  defp summary(code \\ @clean, security \\ @unused) do
    state = JSON.encode!(%{code_review: code, security_review: security})

    %{
      "author" => @codex,
      "editor" => @codex,
      "body" => """
      <!-- codex-pull-request-review-summary -->
      <!-- codex-review-state:v1 #{state} -->

      <details><summary>Codex Review Summary</summary></details>
      """
    }
  end

  defp review(comments \\ [summary()]) do
    %{
      "state" => "OPEN",
      "isDraft" => false,
      "isCrossRepository" => false,
      "headRefName" => "feature/1",
      "headRefOid" => @sha,
      "baseRefName" => "main",
      "mergeStateStatus" => "CLEAN",
      "reviewDecision" => nil,
      "reviewRequests" => %{"totalCount" => 0},
      "latestOpinionatedReviews" => @empty,
      "reviewThreads" => @empty,
      "commits" => %{"nodes" => [%{"commit" => %{"oid" => @sha, "statusCheckRollup" => nil}}]},
      "comments" => %{"nodes" => comments}
    }
  end

  defp ready?(review), do: AutoMerge.ready?(review, "feature/1", "main")

  test "accepts a clean current review with passing checks and resolved conversations" do
    pr =
      review([summary(@clean, @clean)])
      |> put_in(["commits", "nodes", Access.at(0), "commit", "statusCheckRollup"], %{
        "state" => "SUCCESS"
      })
      |> put_in(["reviewThreads", "nodes"], [%{"isResolved" => true}])
      |> put_in(["latestOpinionatedReviews", "nodes"], [%{"state" => "APPROVED"}])

    assert ready?(pr)
  end

  test "only an unambiguous Codex summary can authorize the merge" do
    user = %{"__typename" => "User", "login" => "chatgpt-codex-connector"}

    for comments <- [
          [],
          [%{summary() | "author" => user}],
          [%{summary() | "editor" => user}],
          [%{summary() | "author" => %{@codex | "login" => "another-bot"}}],
          [%{summary() | "body" => "Looks good 👍"}],
          [
            %{
              summary()
              | "body" =>
                  "<!-- codex-pull-request-review-summary -->\n<!-- codex-review-state:v1 {bad} -->"
            }
          ],
          [summary(), summary(%{@clean | "status" => "running"})]
        ] do
      refute ready?(review(comments))
    end
  end

  test "findings, stale commits and incomplete code or security reviews keep the PR open" do
    for invalid <- [
          %{@clean | "commit_sha" => String.duplicate("a", 40)},
          %{@clean | "status" => "running"},
          %{@clean | "has_any_findings" => true},
          %{@clean | "has_unresolved_findings" => true},
          Map.delete(@clean, "has_any_findings")
        ] do
      refute ready?(review([summary(invalid)]))
      refute ready?(review([summary(@clean, invalid)]))
    end
  end

  test "branch mismatches, blocked PRs, pending checks and human review holds prevent merging" do
    for change <- [
          %{"headRefName" => "feature/2"},
          %{"baseRefName" => "production"},
          %{"isCrossRepository" => true},
          %{"isDraft" => true},
          %{"state" => "CLOSED"},
          %{"mergeStateStatus" => "BLOCKED"},
          %{"reviewDecision" => "REVIEW_REQUIRED"},
          %{"reviewDecision" => "CHANGES_REQUESTED"},
          %{"reviewRequests" => %{"totalCount" => 1}},
          %{
            "latestOpinionatedReviews" => %{
              @empty
              | "nodes" => [%{"state" => "CHANGES_REQUESTED"}]
            }
          },
          %{"reviewThreads" => %{@empty | "nodes" => [%{"isResolved" => false}]}},
          %{"reviewThreads" => %{@empty | "pageInfo" => %{"hasNextPage" => true}}}
        ] do
      refute ready?(Map.merge(review(), change)), inspect(change)
    end

    for state <- ["PENDING", "FAILURE"] do
      refute ready?(
               put_in(
                 review(),
                 ["commits", "nodes", Access.at(0), "commit", "statusCheckRollup"],
                 %{"state" => state}
               )
             )
    end
  end

  describe "review polling" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} = context do
      project = project_fixture(%{enabled: Map.get(context, :enabled, true)})
      settings_fixture()
      start_workers(dir)

      run =
        run_fixture(project, "shop-1", %{
          status: :completed,
          branch: "feature/1",
          pr_url: "https://github.com/acme/shop/pull/76"
        })

      %{run: run}
    end

    test "merges the reviewed SHA once and moves the issue to Done on confirmation", %{run: run} do
      stub_github(status: "Review", review: review())
      assert :ok = Poller.poll()
      assert_received {:github_merge, "76", %{"sha" => @sha, "merge_method" => "merge"}}
      assert_received {:github_status, "item-1", "option:Done"}
      assert Runs.get_run!(run.id).status == :merged
      assert :ok = Poller.poll()
      refute_received {:github_merge, _, _}
    end

    test "a manual board move suspends merging", %{run: run} do
      stub_github(status: "In Progress", review: review())
      assert {:ok, %{status: :completed}} = Coordinator.sync_review(run.id)
      refute_received {:github_merge, _, _}
    end

    test "resolving a merge conflict requires a clean review of the new head", %{run: run} do
      stub_github(status: "Review", review: %{review() | "mergeStateStatus" => "DIRTY"})
      assert {:ok, %{status: :completed}} = Coordinator.sync_review(run.id)
      refute_received {:github_merge, _, _}

      sha = String.duplicate("b", 40)

      resolved =
        review()
        |> Map.put("headRefOid", sha)
        |> put_in(["commits", "nodes", Access.at(0), "commit", "oid"], sha)

      stub_github(status: "Review", review: resolved)
      assert {:ok, %{status: :completed}} = Coordinator.sync_review(run.id)
      refute_received {:github_merge, _, _}

      reviewed =
        put_in(resolved, ["comments", "nodes"], [summary(%{@clean | "commit_sha" => sha})])

      stub_github(status: "Review", review: reviewed)
      assert {:ok, %{status: :merged}} = Coordinator.sync_review(run.id)
      assert_received {:github_merge, "76", %{"sha" => ^sha}}
    end

    defp reversed_handoff(workflow_time, handoff_time) do
      workflow = %{
        "project" => %{"id" => "project-1"},
        "previousStatus" => "Review",
        "status" => "In Progress",
        "createdAt" => workflow_time,
        "actor" => %{"login" => "github-project-automation"}
      }

      handoff = %{
        "project" => %{"id" => "project-1"},
        "previousStatus" => "In Progress",
        "status" => "Review",
        "createdAt" => handoff_time,
        "actor" => %{"login" => "runner"}
      }

      [status: "In Progress", review: review(), status_changes: [workflow, handoff]]
    end

    test "an automated reversal can reach the timeline before the hand-off", %{run: run} do
      opts = reversed_handoff("2026-12-18T22:59:00Z", "2026-12-18T22:59:01Z")
      stub_github(Keyword.put(opts, :status_updated_at, "2026-12-18T22:59:00Z"))
      assert {:ok, %{status: :merged}} = Coordinator.sync_review(run.id)
      assert_received {:github_status, "item-1", "option:Review"}
      assert_received {:github_merge, "76", %{"sha" => @sha}}
      assert_received {:github_status, "item-1", "option:Done"}
    end

    test "the field can update a second before both timeline events", %{run: run} do
      opts = reversed_handoff("2026-12-18T23:26:20Z", "2026-12-18T23:26:20Z")
      stub_github(Keyword.put(opts, :status_updated_at, "2026-12-18T23:26:19Z"))
      assert :ok = Poller.poll()
      assert Runs.get_run!(run.id).status == :merged
      assert_received {:github_status, "item-1", "option:Review"}
      assert_received {:github_merge, "76", %{"sha" => @sha}}
      assert_received {:github_status, "item-1", "option:Done"}
    end

    test "a newer manual hold or an unrelated field timestamp blocks the repair", %{run: run} do
      opts = reversed_handoff("2026-12-18T23:26:20Z", "2026-12-18T23:26:20Z")

      for time <- ["2026-12-18T23:26:21Z", "2026-12-18T23:26:14Z", "invalid", nil] do
        stub_github(Keyword.put(opts, :status_updated_at, time))
        assert {:ok, %{status: :completed}} = Coordinator.sync_review(run.id)
        refute_received {:github_status, _, _}
        refute_received {:github_merge, _, _}
      end
    end

    test "a five-second event delay is accepted across a minute boundary", %{run: run} do
      opts = reversed_handoff("2026-12-18T23:27:02Z", "2026-12-18T23:27:02Z")
      stub_github(Keyword.put(opts, :status_updated_at, "2026-12-18T23:26:57Z"))
      assert {:ok, %{status: :merged}} = Coordinator.sync_review(run.id)
      assert_received {:github_merge, "76", %{"sha" => @sha}}
    end

    @tag enabled: false
    test "disabled projects do not auto-merge", %{run: run} do
      stub_github(status: "Review", review: review())
      assert {:ok, %{status: :completed}} = Coordinator.sync_review(run.id)
      refute_received {:github_merge, _, _}
    end

    test "a concurrent push or unconfirmed merge keeps the review open", %{run: run} do
      for result <- [{409, %{"message" => "Head moved"}}, {200, %{"merged" => false}}] do
        stub_github(status: "Review", review: review(), merge_result: result)
        assert {:error, _} = Coordinator.sync_review(run.id)
        assert_received {:github_merge, "76", %{"sha" => @sha}}
        assert Runs.get_run!(run.id).status == :completed
        refute_received {:github_status, _, _}
      end
    end
  end
end
