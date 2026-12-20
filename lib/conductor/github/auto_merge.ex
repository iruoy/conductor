defmodule Conductor.GitHub.AutoMerge do
  @moduledoc """
  Decides whether a run's PR needs a follow-up, can merge, or must wait. The structured
  Codex summary identifies the commit that was actually reviewed.
  """

  @codex %{"__typename" => "Bot", "login" => "chatgpt-codex-connector"}
  @summary "<!-- codex-pull-request-review-summary -->"
  @state ~r/\A\s*<!-- codex-review-state:v1 (\{[^\r\n]*\}) -->/

  def ready?(pr, branch, base), do: action(pr, branch, base) == :merge

  # A conflicting PR must pass the same review and ownership checks as a clean one.
  # Never send the agent back to a branch on the strength of a conflict alone.
  def action(pr, branch, base, conflict \\ %{}) do
    if eligible?(pr, branch, base) do
      case verdict(pr["comments"]["nodes"]) do
        {:clean, reviewed} -> clean_action(pr, reviewed, conflict)
        _ -> :wait
      end
    else
      :wait
    end
  end

  defp clean_action(pr, reviewed, conflict) do
    sha = pr["headRefOid"]
    # On a conflicted PR, baseRefOid can still refer to the commit at PR creation.
    base_sha = get_in(pr, ["baseRef", "target", "oid"])

    cond do
      sha == reviewed and pr["mergeStateStatus"] == "CLEAN" ->
        :merge

      sha == reviewed and pr["mergeStateStatus"] == "DIRTY" and
        sha?(base_sha) and conflict["attempt"] != sha ->
        {:resolve, base_sha}

      reviewed == conflict["attempt"] and reviewed != sha ->
        :review_resolution

      true ->
        :wait
    end
  end

  defp eligible?(
         %{
           "state" => "OPEN",
           "isDraft" => false,
           "isCrossRepository" => false,
           "headRefName" => branch,
           "headRefOid" => sha,
           "baseRefName" => base,
           "reviewDecision" => decision,
           "reviewRequests" => %{"totalCount" => 0},
           "commits" => %{
             "nodes" => [%{"commit" => %{"oid" => sha, "statusCheckRollup" => checks}}]
           },
           "comments" => %{"nodes" => comments}
         } = pr,
         branch,
         base
       )
       when is_binary(branch) and is_binary(sha) and byte_size(sha) == 40 and
              decision in [nil, "APPROVED"] and is_list(comments) do
    sha?(sha) and (is_nil(checks) or match?(%{"state" => "SUCCESS"}, checks)) and
      all?(pr["latestOpinionatedReviews"], &match?(%{"state" => "APPROVED"}, &1)) and
      all?(pr["reviewThreads"], &match?(%{"isResolved" => true}, &1))
  end

  defp eligible?(_, _, _), do: false

  defp sha?(value), do: is_binary(value) and String.match?(value, ~r/\A[0-9a-f]{40}\z/)

  # A partial page could hide a request for changes or an unresolved discussion.
  defp all?(%{"pageInfo" => %{"hasNextPage" => false}, "nodes" => nodes}, predicate)
       when is_list(nodes),
       do: Enum.all?(nodes, predicate)

  defp all?(_, _), do: false

  defp verdict(comments) do
    summaries =
      for %{"author" => @codex, "body" => @summary <> body} = comment <- comments,
          do: {comment["editor"], body}

    with [{editor, body}] when editor in [nil, @codex] <- summaries,
         [_, json] <- Regex.run(@state, body),
         {:ok, %{"code_review" => %{"commit_sha" => sha} = code} = state} <- JSON.decode(json),
         true <- sha?(sha) and security_clear?(state["security_review"], sha) do
      if clean?(code, sha), do: {:clean, sha}
    else
      _ -> nil
    end
  end

  # The security review is optional. If it ran, it must also be clean on this commit.
  defp security_clear?(nil, _sha), do: true

  defp security_clear?(
         %{
           "status" => nil,
           "commit_sha" => nil,
           "has_any_findings" => nil,
           "has_unresolved_findings" => nil
         },
         _sha
       ),
       do: true

  defp security_clear?(review, sha), do: clean?(review, sha)

  defp clean?(
         %{
           "commit_sha" => sha,
           "status" => "completed",
           "has_any_findings" => false,
           "has_unresolved_findings" => false
         },
         sha
       ),
       do: true

  defp clean?(_, _), do: false
end
