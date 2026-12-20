defmodule Conductor.GitHub do
  @moduledoc """
  GitHub client with a bearer token: GraphQL for the issues of a GitHub Project, REST for branches and pull requests.

  A Conductor project points at a GitHub Project (`project_owner`, `project_number`) and reads three of its
  single-select fields per issue: `Status` (the workflow), `Size` (the complexity of a subtask) and `Priority` (the
  order in which issues are worked, by the order of the field's options). Subtasks are sub-issues in the same
  repository; "blocked by" relationships are the dependencies.

  Configure with `config :conductor, Conductor.GitHub, token: ...` (see runtime.exs) and optionally `req_options`
  (tests pass `plug: {Req.Test, Conductor.GitHub}`).
  """

  @item_fields """
  fragment itemFields on ProjectV2Item {
    id
    project { id }
    status: fieldValueByName(name: "Status") { ... on ProjectV2ItemFieldSingleSelectValue { name updatedAt } }
    size: fieldValueByName(name: "Size") { ... on ProjectV2ItemFieldSingleSelectValue { name } }
    priority: fieldValueByName(name: "Priority") { ... on ProjectV2ItemFieldSingleSelectValue { name } }
  }
  """

  @issue_fields """
  fragment issueFields on Issue {
    number
    title
    body
    state
    url
    repository { nameWithOwner }
    issueType { name }
    labels(first: 50) { nodes { name } }
    assignees(first: 20) { nodes { login } }
    parent { state assignees(first: 20) { nodes { login } } }
    blockedBy(first: 50) { nodes { number state repository { nameWithOwner } } }
  }
  """

  @status_field """
  status: field(name: "Status") { ... on ProjectV2SingleSelectField { id options { id name } } }
  """

  @meta_query """
  query Meta($owner: String!, $number: Int!) {
    repositoryOwner(login: $owner) {
      ... on ProjectV2Owner {
        projectV2(number: $number) {
          id
          #{@status_field}
          priority: field(name: "Priority") { ... on ProjectV2SingleSelectField { options { name } } }
        }
      }
    }
  }
  """

  @items_query """
  query Items($owner: String!, $number: Int!, $cursor: String, $filter: String) {
    repositoryOwner(login: $owner) {
      ... on ProjectV2Owner {
        projectV2(number: $number) {
          items(first: 100, after: $cursor, query: $filter) {
            pageInfo { hasNextPage endCursor }
            nodes { ...itemFields content { ... on Issue { ...issueFields } } }
          }
        }
      }
    }
  }
  #{@item_fields}
  #{@issue_fields}
  """

  @issue_query """
  query Issue($owner: String!, $name: String!, $number: Int!) {
    repository(owner: $owner, name: $name) {
      issue(number: $number) {
        ...issueFields
        projectItems(first: 50) { nodes { ...itemFields } }
        subIssues(first: 100) {
          nodes { ...issueFields projectItems(first: 50) { nodes { ...itemFields } } }
        }
      }
    }
  }
  #{@item_fields}
  #{@issue_fields}
  """

  @item_query """
  query Item($owner: String!, $name: String!, $number: Int!) {
    repository(owner: $owner, name: $name) {
      issue(number: $number) { projectItems(first: 50) { nodes { ...itemFields } } }
    }
  }
  #{@item_fields}
  """

  @review_query """
  query Review($owner: String!, $name: String!, $number: Int!, $projectOwner: String!, $projectNumber: Int!, $pr: Int!) {
    repositoryOwner(login: $projectOwner) {
      ... on ProjectV2Owner { projectV2(number: $projectNumber) { id #{@status_field} } }
    }
    repository(owner: $owner, name: $name) {
      pullRequest(number: $pr) {
        state
        isDraft
        isCrossRepository
        headRefName
        headRefOid
        baseRefName
        baseRef { target { oid } }
        mergeStateStatus
        reviewDecision
        reviewRequests(first: 1) { totalCount }
        latestOpinionatedReviews(first: 100) { nodes { state } pageInfo { hasNextPage } }
        reviewThreads(first: 100) {
          nodes {
            id isResolved isOutdated path line
            comments(first: 1) {
              totalCount
              nodes {
                id author { __typename login } editor { __typename login }
                originalCommit { oid }
                pullRequestReview { state commit { oid } }
                body
              }
            }
          }
          pageInfo { hasNextPage }
        }
        commits(last: 1) { nodes { commit { oid statusCheckRollup { state } } } }
        comments(last: 100) {
          nodes { author { __typename login } editor { __typename login } body }
        }
      }
      issue(number: $number) {
        state
        projectItems(first: 50) { nodes { ...itemFields } }
        timelineItems(last: 10, itemTypes: [PROJECT_V2_ITEM_STATUS_CHANGED_EVENT]) {
          nodes {
            ... on ProjectV2ItemStatusChangedEvent {
              project { id }
              createdAt
              actor { login }
              wasAutomated
              previousStatus
              status
            }
          }
        }
      }
    }
  }
  #{@item_fields}
  """

  @projects_query """
  query Projects {
    viewer {
      login
      projectsV2(first: 100) { nodes { ...projectFields } }
      organizations(first: 100) { nodes { projectsV2(first: 100) { nodes { ...projectFields } } } }
    }
  }
  fragment projectFields on ProjectV2 {
    id
    number
    title
    closed
    owner { ... on Organization { login } ... on User { login } }
    status: field(name: "Status") { ... on ProjectV2SingleSelectField { options { name } } }
  }
  """

  @set_status_mutation """
  mutation SetStatus($project: ID!, $item: ID!, $field: ID!, $option: String!) {
    updateProjectV2ItemFieldValue(
      input: {projectId: $project, itemId: $item, fieldId: $field, value: {singleSelectOptionId: $option}}
    ) {
      projectV2Item { id }
    }
  }
  """

  ## Issues

  @doc "The identifier of an issue's runs: `<repository name>-<issue number>`."
  def issue_key(project, number), do: "#{project.repo.name}-#{number}"

  @doc "The issue number in an issue key: `shop-12` is `12`."
  def number(key), do: key |> String.split("-") |> List.last() |> String.to_integer()

  @doc """
  The issues to pick up, highest priority first: open issues of the project's repository in the pickup status that
  are assigned to the runner. Issue relationships come before priority: an issue that is blocked by an open issue
  waits for it, and a sub-issue whose open parent is assigned to the runner is left to the parent's run.
  """
  def pickup(project) do
    with {:ok, meta} <- meta(project),
         {:ok, items} <- items(project, nil, []) do
      issues =
        for item <- items,
            issue = item["content"],
            is_map(issue) and is_integer(issue["number"]),
            pickup?(project, item, issue),
            do: snapshot(meta, issue, item)

      {:ok, Enum.sort_by(issues, &{&1["priority_rank"], &1["number"]})}
    end
  end

  defp pickup?(project, item, issue) do
    in_repo?(project.repo, issue) and open?(issue) and
      same?(get_in(item, ["status", "name"]), project.pickup_status) and
      assigned?(issue, project.runner_login) and
      not Enum.any?(nodes(issue["blockedBy"]), &open?/1) and
      not subtask_of_runner?(project, issue["parent"])
  end

  defp subtask_of_runner?(project, %{} = parent),
    do: open?(parent) and assigned?(parent, project.runner_login)

  defp subtask_of_runner?(_project, _parent), do: false

  defp open?(issue), do: issue["state"] == "OPEN"

  defp assigned?(issue, login),
    do: Enum.any?(nodes(issue["assignees"]), &same?(&1["login"], login))

  defp items(project, cursor, acc) do
    variables = Map.merge(project_variables(project), %{cursor: cursor, filter: filter(project)})

    with {:ok, data} <- graphql(@items_query, variables),
         {:ok, github_project} <- project_data(project, data) do
      page = github_project["items"]
      acc = acc ++ nodes(page)

      if page["pageInfo"]["hasNextPage"],
        do: items(project, page["pageInfo"]["endCursor"], acc),
        else: {:ok, acc}
    end
  end

  defp filter(project), do: if(blank?(project.item_filter), do: nil, else: project.item_filter)

  @doc """
  An issue with its subtasks, as the plain map stored in `runs.issue_snapshot`. The subtasks are the sub-issues in
  the same repository, highest priority first; `blocked_by` lists the keys (`#12`) of the issues one is blocked by.
  """
  def issue(project, number) do
    with {:ok, meta} <- meta(project),
         {:ok, data} <- graphql(@issue_query, repo_variables(project.repo, number)),
         %{} = issue <- get_in(data, ["repository", "issue"]) || not_found(project, number) do
      subtasks =
        for sub <- nodes(issue["subIssues"]), in_repo?(project.repo, sub) do
          snapshot(meta, sub, project_item(meta, sub))
        end

      {:ok,
       meta
       |> snapshot(issue, project_item(meta, issue))
       |> Map.put("subtasks", Enum.sort_by(subtasks, & &1["priority_rank"]))}
    end
  end

  @doc "Closes an issue as completed: GitHub counts a sub-issue as done once it is closed, whatever its status says."
  def close_issue(repo, number) do
    with {:ok, _} <-
           request(
             method: :patch,
             url: "/repos/#{repo_name(repo)}/issues/#{number}",
             json: %{state: "closed", state_reason: "completed"}
           ),
         do: :ok
  end

  @doc """
  Moves an issue to the option of the project's Status field named `status`. A no-op when it is already there.
  An issue that is not in the project is an error, or `{:ok, :not_in_project}` with `missing: :skip`.
  """
  def transition(project, number, status, opts \\ []) do
    # The status is checked first, also for an issue that turns out not to be in the project.
    with {:ok, meta} <- meta(project),
         %{} = option <- status_option(project, meta, status),
         {:ok, data} <- graphql(@item_query, repo_variables(project.repo, number)),
         %{} = issue <- get_in(data, ["repository", "issue"]) || not_found(project, number),
         %{} = item <- project_item(meta, issue) || missing(number, opts) do
      set_status(meta, item, option)
    end
  end

  @doc """
  Reads the PR and issue together. Restore a hand-off undone by project automation, but withhold
  the PR from automatic merging if the issue was closed, removed or moved out of review by hand.
  """
  def review(project, number, pr_number) do
    variables =
      Map.merge(repo_variables(project.repo, number), %{
        projectOwner: project.project_owner,
        projectNumber: project.project_number,
        pr: pr_number
      })

    with {:ok, data} <- graphql(@review_query, variables),
         {:ok, meta} <- meta(project, data),
         %{} = issue <- get_in(data, ["repository", "issue"]) || not_found(project, number) do
      item = project_item(meta, issue)
      status = get_in(item, ["status", "name"])
      pr = get_in(data, ["repository", "pullRequest"])

      cond do
        not open?(issue) ->
          {:ok, nil}

        same?(status, project.handoff_status) ->
          {:ok, pr}

        same?(status, project.active_status) and review_reverted?(project, item, issue) ->
          with %{} = option <- status_option(project, meta, project.handoff_status),
               {:ok, _} <- set_status(meta, item, option) do
            {:ok, pr}
          end

        true ->
          {:ok, nil}
      end
    end
  end

  defp review_reverted?(project, item, issue) do
    changes =
      issue["timelineItems"]
      |> nodes()
      |> Enum.filter(&(get_in(&1, ["project", "id"]) == item["project"]["id"]))
      |> Enum.reverse()

    case changes do
      [latest, previous | _] ->
        # GitHub can list the hand-off after the workflow that undid it.
        automated_reversal?(project, latest) or
          (same?(latest["previousStatus"], project.active_status) and
             same?(latest["status"], project.handoff_status) and
             automated_reversal?(project, previous) and
             matches_board_write?(item["status"]["updatedAt"], previous["createdAt"]))

      [latest] ->
        automated_reversal?(project, latest)

      [] ->
        false
    end
  end

  # GitHub can publish the timeline event a few seconds after the field write.
  # Never attribute a newer write to an older event. It could be a manual hold.
  defp matches_board_write?(updated_at, created_at)
       when is_binary(updated_at) and is_binary(created_at) do
    with {:ok, written, _} <- DateTime.from_iso8601(updated_at),
         {:ok, recorded, _} <- DateTime.from_iso8601(created_at) do
      DateTime.diff(recorded, written, :microsecond) in 0..5_000_000
    else
      _ -> false
    end
  end

  defp matches_board_write?(_, _), do: false

  defp automated_reversal?(project, change) do
    # The project bot can report wasAutomated: false.
    (change["wasAutomated"] == true or
       get_in(change, ["actor", "login"]) == "github-project-automation") and
      same?(change["previousStatus"], project.handoff_status) and
      same?(change["status"], project.active_status)
  end

  defp status_option(project, meta, status) do
    Enum.find(meta.statuses, &same?(&1["name"], status)) ||
      {:error, "#{project_name(project)} has no status #{status}"}
  end

  defp set_status(meta, item, option) do
    if same?(get_in(item, ["status", "name"]), option["name"]) do
      {:ok, :unchanged}
    else
      variables = %{
        project: meta.id,
        item: item["id"],
        field: meta.status_field,
        option: option["id"]
      }

      with {:ok, _} <- graphql(@set_status_mutation, variables), do: {:ok, :transitioned}
    end
  end

  defp missing(number, opts) do
    if opts[:missing] == :skip,
      do: {:ok, :not_in_project},
      else: {:error, "##{number} is not in the project"}
  end

  defp meta(project) do
    with {:ok, data} <- graphql(@meta_query, project_variables(project)), do: meta(project, data)
  end

  defp meta(project, data) do
    with {:ok, github_project} <- project_data(project, data) do
      case github_project["status"] do
        %{"id" => field, "options" => statuses} ->
          priorities =
            for option <- get_in(github_project, ["priority", "options"]) || [],
                do: option["name"]

          {:ok,
           %{
             id: github_project["id"],
             status_field: field,
             statuses: statuses,
             priorities: priorities
           }}

        _ ->
          {:error, "#{project_name(project)} has no single-select Status field"}
      end
    end
  end

  defp project_data(project, data) do
    case get_in(data, ["repositoryOwner", "projectV2"]) do
      %{} = github_project -> {:ok, github_project}
      _ -> {:error, "#{project_name(project)} was not found"}
    end
  end

  defp snapshot(meta, issue, item) do
    item = item || %{}
    priority = get_in(item, ["priority", "name"])
    repo = get_in(issue, ["repository", "nameWithOwner"])

    blocked_by =
      for blocker <- nodes(issue["blockedBy"]),
          same?(get_in(blocker, ["repository", "nameWithOwner"]), repo),
          do: "##{blocker["number"]}"

    %{
      "key" => "##{issue["number"]}",
      "number" => issue["number"],
      "summary" => issue["title"],
      "description" => issue["body"] || "",
      "url" => issue["url"],
      "type" => type(issue),
      "labels" => label_names(issue),
      "status" => get_in(item, ["status", "name"]) || String.downcase(issue["state"] || ""),
      "size" => get_in(item, ["size", "name"]),
      "priority" => priority,
      # The position of the priority among the field's options; issues without one come last.
      "priority_rank" =>
        Enum.find_index(meta.priorities, &same?(&1, priority)) || length(meta.priorities),
      "item_id" => item["id"],
      "blocked_by" => blocked_by
    }
  end

  # The issue type when the organization uses them, else Bug for an issue with a bug label.
  defp type(issue) do
    get_in(issue, ["issueType", "name"]) ||
      if Enum.any?(label_names(issue), &String.contains?(String.downcase(&1), "bug")), do: "Bug"
  end

  defp label_names(issue), do: for(label <- nodes(issue["labels"]), do: label["name"])

  defp project_item(meta, issue),
    do: Enum.find(nodes(issue["projectItems"]), &(get_in(&1, ["project", "id"]) == meta.id))

  # Sub-issues may live in other repositories, where the run has no working tree.
  defp in_repo?(repo, issue),
    do: same?(get_in(issue, ["repository", "nameWithOwner"]), repo_name(repo))

  defp nodes(%{"nodes" => nodes}) when is_list(nodes), do: Enum.reject(nodes, &is_nil/1)
  defp nodes(_), do: []

  defp not_found(project, number),
    do: {:error, "#{repo_name(project.repo)}##{number} was not found"}

  defp project_name(project),
    do: "GitHub project #{project.project_owner}/#{project.project_number}"

  defp project_variables(project),
    do: %{owner: project.project_owner, number: project.project_number}

  defp repo_variables(repo, number), do: %{owner: repo.owner, name: repo.slug, number: number}

  ## Repositories

  @doc """
  The repositories the token's account can reach that are not archived, by full name, as the attributes of a
  `Conductor.Config.Repository` (cloned over SSH) with their `full_name`.
  """
  def repositories, do: repositories(1, [])

  defp repositories(page, acc) do
    params = [per_page: 100, page: page, sort: "full_name"]

    with {:ok, repos} <- request(url: "/user/repos", params: params) do
      acc =
        acc ++
          for repo <- repos, not repo["archived"] do
            %{
              "full_name" => repo["full_name"],
              "name" => repo["name"],
              "owner" => repo["owner"]["login"],
              "slug" => repo["name"],
              "clone_url" => repo["ssh_url"]
            }
          end

      if length(repos) == 100, do: repositories(page + 1, acc), else: {:ok, acc}
    end
  end

  ## Projects

  @doc """
  The login of the token's account and the open GitHub Projects it and its organizations own, by owner and number,
  as the attributes of a `Conductor.Config.Project` with their `title` and the `statuses` of the Status field.
  Organizations that do not let the token in are left out.
  """
  def projects do
    # Not `graphql/2`: organizations that refuse the token add errors next to the data of the others.
    case request(method: :post, url: "/graphql", json: %{query: @projects_query, variables: %{}}) do
      {:ok, %{"data" => %{"viewer" => %{} = viewer}}} ->
        organizations = Enum.flat_map(nodes(viewer["organizations"]), &nodes(&1["projectsV2"]))

        projects =
          for project <- Enum.uniq_by(nodes(viewer["projectsV2"]) ++ organizations, & &1["id"]),
              not project["closed"] do
            %{
              "project_owner" => project["owner"]["login"],
              "project_number" => project["number"],
              "title" => project["title"],
              "statuses" =>
                for(option <- get_in(project, ["status", "options"]) || [], do: option["name"])
            }
          end

        {:ok,
         %{
           login: viewer["login"],
           projects: Enum.sort_by(projects, &{&1["project_owner"], &1["project_number"]})
         }}

      {:ok, %{"errors" => [_ | _] = errors}} ->
        {:error, "GitHub: #{Enum.map_join(errors, "; ", & &1["message"])}"}

      {:ok, body} ->
        {:error, "GitHub: unexpected GraphQL response #{inspect(body)}"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  ## Branches and pull requests

  def branch_exists?(repo, branch) do
    case response(url: "#{repo_path(repo)}/branches/#{URI.encode(branch)}") do
      {:ok, %Req.Response{status: status}} when status in 200..299 -> {:ok, true}
      {:ok, %Req.Response{status: 404}} -> {:ok, false}
      {:ok, %Req.Response{status: status, body: body}} -> http_error(status, body)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Returns the web URL of the open PR from `branch`, creating it into `base` when there is none."
  def find_or_create_pr(repo, branch, base, title, description) do
    params = [head: "#{repo.owner}:#{branch}", state: "open"]

    with {:ok, existing} <- request(url: "#{repo_path(repo)}/pulls", params: params) do
      case existing do
        [pr | _] ->
          {:ok, pr["html_url"]}

        [] ->
          body = %{title: title, body: description, head: branch, base: base}

          with {:ok, pr} <- request(method: :post, url: "#{repo_path(repo)}/pulls", json: body) do
            {:ok, pr["html_url"]}
          end
      end
    end
  end

  @doc "Reads the recorded PR from this repository; a board status is not proof of a merge."
  def pull_request(repo, url) when is_binary(url) do
    case Regex.run(~r{\Ahttps://github\.com/([^/]+)/([^/]+)/pull/(\d+)\z}, url) do
      [_, owner, slug, number] when owner == repo.owner and slug == repo.slug ->
        with {:ok, %{"state" => state, "merged" => merged} = pr} <-
               request(url: "#{repo_path(repo)}/pulls/#{number}"),
             true <- state in ["open", "closed"] and is_boolean(merged) do
          {:ok, Map.put(pr, "number", String.to_integer(number))}
        else
          {:error, _} = error -> error
          _ -> {:error, "GitHub returned an invalid pull request state"}
        end

      _ ->
        {:error, "Invalid pull request URL for this repository"}
    end
  end

  def pull_request(_repo, _url), do: {:error, "No pull request recorded"}

  @doc "Asks Codex to review a pushed fix. The marker survives an ambiguous HTTP result."
  def request_review(repo, number, pr) do
    body = "@codex review\n\n<!-- conductor-review:#{pr["headRefOid"]} -->"

    if Enum.any?(pr["comments"]["nodes"], &(&1["body"] == body)) do
      :ok
    else
      with {:ok, %{"id" => _}} <-
             request(
               method: :post,
               url: "#{repo_path(repo)}/issues/#{number}/comments",
               json: %{body: body},
               retry: false
             ) do
        :ok
      else
        {:ok, _} -> {:error, "GitHub did not confirm the review request on PR ##{number}"}
        error -> error
      end
    end
  end

  @resolve_thread """
  mutation ResolveReviewThread($id: ID!) {
    resolveReviewThread(input: {threadId: $id}) { thread { id isResolved } }
  }
  """

  @doc "Resolves one verified Codex finding. The next poll rechecks the PR before merging."
  def resolve_review_thread(id) do
    case graphql(@resolve_thread, %{id: id}) do
      {:ok, %{"resolveReviewThread" => %{"thread" => %{"id" => ^id, "isResolved" => true}}}} ->
        :ok

      {:ok, _} ->
        {:error, "GitHub did not confirm the review thread was resolved"}

      error ->
        error
    end
  end

  @doc "Merges only the reviewed commit. If the branch moved, GitHub rejects the request."
  def merge_pull_request(repo, number, sha) do
    case request(
           method: :put,
           url: "#{repo_path(repo)}/pulls/#{number}/merge",
           json: %{sha: sha, merge_method: "merge"},
           retry: false
         ) do
      {:ok, %{"merged" => true}} -> :ok
      {:ok, _} -> {:error, "GitHub did not confirm the merge of PR ##{number}"}
      error -> error
    end
  end

  ## HTTP

  defp repo_name(repo), do: "#{repo.owner}/#{repo.slug}"
  defp repo_path(repo), do: "/repos/#{repo_name(repo)}"

  defp same?(a, b), do: is_binary(a) and is_binary(b) and String.downcase(a) == String.downcase(b)
  defp blank?(value), do: value in [nil, ""] or String.trim(value) == ""

  defp graphql(query, variables) do
    case request(method: :post, url: "/graphql", json: %{query: query, variables: variables}) do
      {:ok, %{"errors" => [_ | _] = errors}} ->
        {:error, "GitHub: #{Enum.map_join(errors, "; ", & &1["message"])}"}

      {:ok, %{"data" => data}} ->
        {:ok, data}

      {:ok, body} ->
        {:error, "GitHub: unexpected GraphQL response #{inspect(body)}"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp request(options) do
    case response(options) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 -> {:ok, body}
      {:ok, %Req.Response{status: status, body: body}} -> http_error(status, body)
      {:error, reason} -> {:error, reason}
    end
  end

  defp http_error(status, body), do: {:error, "GitHub HTTP #{status}: #{inspect(body)}"}

  defp response(options) do
    config = Application.get_env(:conductor, __MODULE__, [])

    if blank?(config[:token]),
      do: {:error, "GitHub is not configured (set GITHUB_TOKEN)"},
      else: do_request(config, options)
  end

  defp do_request(config, options) do
    [
      base_url: "https://api.github.com",
      auth: {:bearer, config[:token]},
      headers: [accept: "application/vnd.github+json", x_github_api_version: "2022-11-28"],
      retry: :transient,
      max_retries: 2
    ]
    |> Keyword.merge(config[:req_options] || [])
    |> Keyword.merge(options)
    |> Req.request()
    |> case do
      {:ok, response} -> {:ok, response}
      {:error, exception} -> {:error, Exception.message(exception)}
    end
  end
end
