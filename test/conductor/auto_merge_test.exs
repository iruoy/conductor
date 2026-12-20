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

  defp at_head(pr, sha) do
    pr
    |> Map.put("headRefOid", sha)
    |> put_in(["commits", "nodes", Access.at(0), "commit", "oid"], sha)
  end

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

  test "a conflict alone cannot restart a run" do
    dirty =
      Map.merge(review(), %{
        "mergeStateStatus" => "DIRTY",
        "baseRefOid" => String.duplicate("a", 40),
        "baseRef" => %{"target" => %{"oid" => String.duplicate("b", 40)}}
      })

    assert AutoMerge.action(dirty, "feature/1", "main") == {:resolve, String.duplicate("b", 40)}
    refute ready?(dirty)

    for change <- [
          %{"headRefName" => "feature/2"},
          %{"baseRefName" => "production"},
          %{"baseRef" => nil},
          %{"isCrossRepository" => true},
          %{"isDraft" => true},
          %{"state" => "CLOSED"},
          %{"reviewRequests" => %{"totalCount" => 1}},
          %{"reviewDecision" => "CHANGES_REQUESTED"},
          %{"reviewThreads" => %{@empty | "nodes" => [%{"isResolved" => false}]}},
          %{"comments" => %{"nodes" => []}},
          %{"comments" => %{"nodes" => [summary(%{@clean | "has_any_findings" => true})]}},
          %{
            "comments" => %{
              "nodes" => [summary(%{@clean | "commit_sha" => String.duplicate("c", 40)})]
            }
          }
        ] do
      assert AutoMerge.action(Map.merge(dirty, change), "feature/1", "main") == :wait
    end
  end

  test "a repair review is only requested for the specific stale Codex verdict" do
    next = String.duplicate("b", 40)
    repaired = at_head(review(), next)
    conflict = %{"attempt" => @sha}

    assert AutoMerge.action(repaired, "feature/1", "main", conflict) == :review_resolution
    assert AutoMerge.action(repaired, "feature/1", "main", %{"attempt" => next}) == :wait

    pending = summary(%{@clean | "commit_sha" => next, "status" => "running"})

    for pr <- [
          %{repaired | "isDraft" => true},
          %{repaired | "isCrossRepository" => true},
          %{repaired | "reviewDecision" => "CHANGES_REQUESTED"},
          put_in(repaired, ["comments", "nodes"], [pending])
        ] do
      assert AutoMerge.action(pr, "feature/1", "main", conflict) == :wait
    end
  end

  defp thread(sha, id \\ "one", text \\ "Recover abandoned runs") do
    comment = %{
      "id" => "comment-" <> id,
      "author" => @codex,
      "editor" => nil,
      "originalCommit" => %{"oid" => sha},
      "pullRequestReview" => %{"state" => "COMMENTED", "commit" => %{"oid" => sha}},
      "body" => "#{text}\n\n<!-- codex-code-review-finding:v1 -->"
    }

    %{
      "id" => id,
      "isResolved" => false,
      "isOutdated" => false,
      "path" => "src/Repository/SynchronizationRunRepository.php",
      "line" => 33,
      "comments" => %{"totalCount" => 1, "nodes" => [comment]}
    }
  end

  defp flagged(sha, threads) do
    code = %{
      @clean
      | "commit_sha" => sha,
        "has_any_findings" => true,
        "has_unresolved_findings" => true
    }

    review([summary(code)])
    |> at_head(sha)
    |> put_in(["reviewThreads", "nodes"], threads)
  end

  defp action(pr, fix \\ %{}), do: AutoMerge.action(pr, "feature/1", "main", %{}, fix)

  test "only current, standalone Codex findings can trigger a fix" do
    original = thread(@sha)
    pr = flagged(@sha, [original, thread(@sha, "two")])
    assert {:fix_findings, [%{id: "one"}, %{id: "two"}]} = action(pr)
    assert :wait = action(pr, nil)
    assert :wait = action(pr, %{"attempt" => @sha})
    assert :wait = action(flagged(@sha, []))
    assert :wait = action(at_head(pr, String.duplicate("a", 40)))
    assert :wait = action(put_in(pr, ["reviewThreads", "pageInfo", "hasNextPage"], true))
    assert :wait = action(put_in(pr, ["reviewRequests", "totalCount"], 1))
    assert :wait = action(%{pr | "isDraft" => true})
    assert :wait = action(%{pr | "isCrossRepository" => true})
    assert :wait = action(%{pr | "reviewDecision" => "CHANGES_REQUESTED"})
    assert :wait = action(%{pr | "headRefName" => "another"})

    human = %{"__typename" => "User", "login" => @codex["login"]}
    comment = ["comments", "nodes", Access.at(0)]

    for other <- [
          %{"isResolved" => false},
          %{original | "isOutdated" => true},
          put_in(original, ["comments", "totalCount"], 2),
          put_in(original, comment ++ ["author"], human),
          put_in(original, comment ++ ["editor"], human),
          put_in(original, comment ++ ["body"], "A comment"),
          put_in(original, comment ++ ["pullRequestReview", "state"], "DISMISSED"),
          put_in(original, comment ++ ["originalCommit", "oid"], String.duplicate("a", 40)),
          thread(String.duplicate("a", 40))
        ] do
      assert :wait = action(flagged(@sha, [thread(@sha, "two"), other]))
    end
  end

  test "a second review can add findings but cannot authorize unrelated or changed threads" do
    next = String.duplicate("b", 40)
    fix = %{"attempt" => @sha, "pushed" => next, "threads" => %{"one" => "comment-one"}}
    old = thread(@sha)
    fresh = thread(next, "two")
    assert {:fix_findings, [%{id: "two"}]} = action(flagged(next, [old, fresh]), fix)
    assert :wait = action(flagged(next, [old]), fix)
    assert :wait = action(at_head(flagged(@sha, [old]), String.duplicate("c", 40)), fix)

    clean =
      review([summary(%{@clean | "commit_sha" => next})])
      |> at_head(next)
      |> put_in(["reviewThreads", "nodes"], [old])

    assert {:resolve_finding, "one"} = action(clean, fix)
    assert :wait = action(clean)
    assert :wait = action(clean, %{fix | "pushed" => @sha})
    assert :wait = action(clean, %{fix | "threads" => %{"one" => "different"}})
    assert :wait = action(put_in(clean, ["reviewThreads", "nodes"], [old, fresh]), fix)

    assert :wait =
             action(
               put_in(
                 clean,
                 ["reviewThreads", "nodes", Access.at(0), "comments", "totalCount"],
                 2
               ),
               fix
             )
  end

  describe "automatic review follow-ups" do
    @describetag :tmp_dir

    defp commit(path, contents) do
      File.write!(Path.join(path, "README.md"), contents)
      git!(path, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-am", contents])
      git!(path, ["rev-parse", "HEAD"])
    end

    setup %{tmp_dir: dir} = context do
      previous = Application.get_env(:conductor, :resolve_conflicts, false)
      Application.put_env(:conductor, :resolve_conflicts, true)
      on_exit(fn -> Application.put_env(:conductor, :resolve_conflicts, previous) end)
      repo = repo_fixture(%{clone_url: git_remote(dir, staging: false)})

      project =
        project_fixture(%{
          repo: repo,
          enabled: true,
          resolve_conflicts: context[:repairs] || false,
          fix_codex_findings: context[:fixes] || false
        })

      settings_fixture()
      stub_github()
      start_workers(dir)
      Runs.subscribe()
      {:ok, _} = Coordinator.enqueue(project, "shop-1", snapshot("shop-1"))
      assert_receive {:run_updated, %{status: :completed}}, 10_000
      run = Runs.get_run!("shop-1-1")
      path = run.workspace_path
      sha = commit(path, "feature")
      git!(path, ["push", "origin", run.branch])
      seed = Path.join(dir, "seed")
      base = commit(seed, "base")
      git!(seed, ["push", repo.clone_url, "main"])
      git!(path, ["fetch", "origin"])
      clean = %{@clean | "commit_sha" => sha}

      dirty =
        review([summary(clean)])
        |> at_head(sha)
        |> Map.merge(%{
          "mergeStateStatus" => "DIRTY",
          "baseRef" => %{"target" => %{"oid" => base}}
        })

      stub_github(status: "Review", review: dirty)
      %{run: run, path: path, dirty: dirty}
    end

    @tag fixes: true
    test "a finding resumes the head, requests one review of its push and closes the old thread before merge",
         %{run: run, path: path, dirty: dirty} do
      Application.put_env(:conductor, :resolve_conflicts, false)
      sha = dirty["headRefOid"]
      original = thread(sha, "one", "Recover abandoned runs [fake:hang]")
      pr = flagged(sha, [original])
      stub_github(status: "Backlog", review: pr)
      assert :ok = Poller.poll()
      assert Runs.review_fix(run.id) == %{}
      settings_fixture(%{max_concurrent: 0})
      stub_github(status: "Review", review: pr)
      assert :ok = Poller.poll()
      assert Runs.review_fix(run.id)["status"] == "queued"
      settings_fixture()
      session = Conductor.FakeOpenCode.head(run.id)
      assert :ok = Poller.poll()
      assert Runs.get_run!(run.id).status == :running
      assert Runs.review_fix(run.id)["attempt"] == sha
      assert :ok = Poller.poll()

      assert [%{"text" => prompt}] =
               for(
                 %{"id" => "msg_review" <> _} = message <-
                   Conductor.FakeOpenCode.messages(session),
                 do: message
               )

      for text <- [sha, run.branch, "mix test", original["path"], "Recover abandoned runs"] do
        assert prompt =~ text
      end

      refute prompt =~ "codex-code-review-finding"

      pushed = commit(path, "fix")
      git!(path, ["push", "origin", run.branch])
      Conductor.FakeOpenCode.settle(run.id, "completed")
      assert_receive {:run_updated, %{status: :completed}}, 5_000
      assert Runs.get_run!(run.id).pr_url == run.pr_url
      assert Runs.review_fix(run.id)["pushed"] == pushed
      # GitHub hasn't seen the push yet.
      assert :ok = Poller.poll()
      refute_received {:github_comment, _, _}
      stub_github(status: "Review", review: at_head(pr, pushed))
      assert :ok = Poller.poll()
      assert_received {:github_comment, "1", "@codex review" <> request}
      assert request =~ pushed
      assert :ok = Poller.poll()
      refute_received {:github_comment, _, _}
      refute_received {:github_resolve, _}
      refute_received {:github_merge, _, _}

      # Like PR #90, GitHub still shows the original unresolved thread as current.
      clean =
        review([summary(%{@clean | "commit_sha" => pushed})])
        |> at_head(pushed)
        |> put_in(["reviewThreads", "nodes"], [original])

      stub_github(status: "Review", review: clean)
      assert :ok = Poller.poll()
      assert_received {:github_resolve, "one"}
      assert :ok = Poller.poll()
      refute_received {:github_resolve, _}
      refute_received {:github_merge, _, _}
      closed = put_in(clean, ["reviewThreads", "nodes", Access.at(0), "isResolved"], true)
      stub_github(status: "Review", review: closed)
      assert :ok = Poller.poll()
      assert_received {:github_merge, "1", %{"sha" => ^pushed}}
      assert Runs.get_run!(run.id).status == :merged
    end

    test "conflict automation alone does not grant permission to fix findings", %{
      run: run,
      dirty: dirty
    } do
      sha = dirty["headRefOid"]
      stub_github(status: "Review", review: flagged(sha, [thread(sha)]))
      assert :ok = Poller.poll()
      assert Runs.review_fix(run.id) == %{}
      assert Runs.get_run!(run.id).status == :completed
      refute_received {:github_comment, _, _}
      refute_received {:github_resolve, _}
    end

    @tag fixes: true
    test "local changes block dispatch and an unchanged attempt cannot repeat", %{
      run: run,
      path: path,
      dirty: dirty
    } do
      sha = dirty["headRefOid"]
      pr = flagged(sha, [thread(sha)])
      stub_github(status: "Review", review: pr)
      File.write!(Path.join(path, "untracked"), "work in progress")
      assert :ok = Poller.poll()
      assert Runs.review_fix(run.id)["status"] == "workspace"
      File.rename!(Path.join(path, "untracked"), Path.join(Path.dirname(path), "saved"))
      assert :ok = Poller.poll()
      assert_receive {:run_updated, %{status: :completed}}, 5_000
      assert Runs.review_fix(run.id)["status"] == "unchanged"
      assert :ok = Poller.poll()
      assert Runs.get_run!(run.id).status == :completed
      next = commit(path, "unrelated")
      git!(path, ["push", "origin", run.branch])
      stub_github(status: "Review", review: at_head(pr, next))
      assert :ok = Poller.poll()
      refute_received {:github_comment, _, _}
      refute_received {:github_resolve, _}
    end

    @tag repairs: true
    test "project opt-in starts the repair on poll with global repairs off", %{run: run} do
      Application.put_env(:conductor, :resolve_conflicts, false)
      assert :ok = Poller.poll()
      assert_receive {:run_updated, %{status: :completed}}, 5_000
      assert Runs.conflict(run.id)["status"] == "resolving"
    end

    test "one approval reuses the run once, requests one review of the pushed merge and waits for that SHA",
         %{
           run: run,
           path: path,
           dirty: dirty
         } do
      Application.put_env(:conductor, :resolve_conflicts, false)
      settings_fixture(%{max_concurrent: 0})
      assert :ok = Poller.poll()
      assert Runs.conflict(run.id)["status"] == "manual"
      assert {:error, :stale_conflict} = Coordinator.resolve_once(run.id, @sha)
      assert {:ok, _} = Coordinator.resolve_once(run.id, dirty["headRefOid"])
      assert Runs.conflict(run.id)["status"] == "queued"
      assert {:error, :stale_conflict} = Coordinator.resolve_once(run.id, dirty["headRefOid"])
      settings_fixture()
      assert :ok = Poller.poll()
      assert_receive {:run_updated, %{status: :completed}}, 5_000
      assert_received {:github_status, "item-1", "option:In Progress"}
      assert Runs.get_run!(run.id).pr_url == run.pr_url
      assert :ok = Poller.poll()
      assert Runs.conflict(run.id)["status"] == "unresolved"

      assert [%{"text" => prompt}] =
               for(
                 %{"id" => "msg_conflict" <> _} = message <-
                   Conductor.FakeOpenCode.messages(Conductor.FakeOpenCode.head(run.id)),
                 do: message
               )

      assert prompt =~ "mix test"
      assert prompt =~ dirty["headRefOid"]
      assert prompt =~ get_in(dirty, ["baseRef", "target", "oid"])
      refute_received {:github_comment, _, _}
      refute_received {:github_merge, _, _}

      # Simulate the agent resolving the actual conflicting checkout.
      assert {_, 1} =
               System.cmd(
                 "git",
                 [
                   "-c",
                   "user.name=t",
                   "-c",
                   "user.email=t@t",
                   "merge",
                   "--no-commit",
                   "origin/main"
                 ],
                 cd: path,
                 stderr_to_stdout: true
               )

      sha = commit(path, "feature and base")
      git!(path, ["push", "origin", run.branch])
      resolved = at_head(%{dirty | "mergeStateStatus" => "CLEAN"}, sha)
      stub_github(status: "Review", review: resolved)
      assert :ok = Poller.poll()
      assert_received {:github_comment, "1", "@codex review" <> request}
      assert request =~ sha
      assert :ok = Poller.poll()
      refute_received {:github_comment, _, _}
      refute_received {:github_merge, _, _}
      assert Runs.conflict(run.id)["status"] == "review_requested"

      reviewed =
        put_in(resolved, ["comments", "nodes"], [summary(%{@clean | "commit_sha" => sha})])

      stub_github(status: "Review", review: reviewed)
      assert :ok = Poller.poll()
      assert_received {:github_merge, "1", %{"sha" => ^sha}}
      assert Runs.get_run!(run.id).status == :merged
    end

    test "manual holds, local changes and a different checkout prevent a repair", %{
      run: run,
      path: path,
      dirty: dirty
    } do
      stub_github(status: "Backlog", review: dirty)
      assert :ok = Poller.poll()
      assert Runs.conflict(run.id) == %{}
      stub_github(status: "Review", review: dirty)
      File.write!(Path.join(path, "untracked"), "work in progress")
      assert :ok = Poller.poll()
      assert Runs.conflict(run.id)["status"] == "workspace"
      File.rename!(Path.join(path, "untracked"), Path.join(Path.dirname(path), "saved"))
      git!(path, ["switch", "--detach"])
      assert :ok = Poller.poll()
      assert Runs.conflict(run.id)["status"] == "workspace"
      assert Runs.get_run!(run.id).status == :completed
      refute_received {:github_comment, _, _}
      refute_received {:github_merge, _, _}
    end

    test "a disabled repair shows the blocker until the conflict clears", %{
      run: run,
      dirty: dirty
    } do
      Application.put_env(:conductor, :resolve_conflicts, false)
      assert :ok = Poller.poll()

      assert %{"base" => "main", "status" => "manual", "head" => head, "pr" => 1} =
               Runs.conflict(run.id)

      assert head == dirty["headRefOid"]
      assert Runs.get_run!(run.id).status == :completed
      stub_github(status: "Review", review: %{dirty | "mergeStateStatus" => "BLOCKED"})
      assert :ok = Poller.poll()
      assert is_nil(Runs.conflict(run.id)["status"])
      refute_received {:github_comment, _, _}
      refute_received {:github_merge, _, _}
    end

    test "one approval cannot start a repair after the reviewed branch has moved", %{
      run: run,
      path: path,
      dirty: dirty
    } do
      Application.put_env(:conductor, :resolve_conflicts, false)
      assert :ok = Poller.poll()
      sha = commit(path, "new feature")
      git!(path, ["push", "origin", run.branch])

      new_pr =
        dirty
        |> at_head(sha)
        |> put_in(["comments", "nodes"], [summary(%{@clean | "commit_sha" => sha})])

      stub_github(status: "Review", review: new_pr)
      assert {:error, :stale_conflict} = Coordinator.resolve_once(run.id, dirty["headRefOid"])
      assert :ok = Poller.poll()
      assert %{"status" => "manual", "head" => ^sha} = Runs.conflict(run.id)
      refute Runs.conflict(run.id)["attempt"]
      refute_received {:github_comment, _, _}
      refute_received {:github_merge, _, _}
    end

    test "a pushed commit missing the conflicting base does not get a review request", %{
      run: run,
      path: path,
      dirty: dirty
    } do
      assert :ok = Poller.poll()
      assert_receive {:run_updated, %{status: :completed}}, 5_000
      sha = commit(path, "unrelated")
      git!(path, ["push", "origin", run.branch])
      stub_github(status: "Review", review: at_head(dirty, sha))
      assert :ok = Poller.poll()
      assert Runs.conflict(run.id)["status"] == "workspace"
      refute_received {:github_comment, _, _}
      refute_received {:github_merge, _, _}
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
