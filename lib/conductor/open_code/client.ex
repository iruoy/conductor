defmodule Conductor.OpenCode.Client do
  @moduledoc """
  The few routes of the opencode v2 HTTP API that Conductor uses, over `Req`.

  Every call answers `{:ok, data}` (the `data` of the response body) or `{:error, %Conductor.OpenCode.Error{}}`. The server is the one
  `Conductor.OpenCode.Server` starts; its URL and password come from `config :conductor, Conductor.OpenCode`.
  """

  alias Conductor.OpenCode.Error

  def info, do: get("/api/info", [])

  ## Integrations: the providers opencode can connect, and the credentials it keeps for them.

  @doc "Every integration with its authentication methods and connections (never a secret), for a directory."
  def integrations(directory), do: get("/api/integration", location: directory)

  @doc "Connects an integration with an API key; `attrs` is `%{key: _, answer: _, label: _}`."
  def connect_key(integration, attrs, directory),
    do: connect(integration, "key", attrs, directory)

  @doc "Connects an integration through credentials kept elsewhere (`%{methodID: _, answer: _, label: _}`)."
  def connect_external(integration, attrs, directory),
    do: connect(integration, "external", attrs, directory)

  @doc "Starts an OAuth sign-in (`%{methodID: _, answer: _, label: _}`): its `attemptID`, `url` and instructions."
  def start_oauth(integration, attrs, directory),
    do: connect(integration, "oauth", attrs, directory)

  @doc "An OAuth sign-in's status: `pending`, `complete` or `failed` (with a `message`)."
  def oauth_status(integration, attempt, directory),
    do:
      get("/api/integration/#{segment(integration)}/connect/oauth/#{segment(attempt)}",
        location: directory
      )

  @doc "Completes an OAuth sign-in with the code (or the redirect URL) the provider gave."
  def complete_oauth(integration, attempt, code, directory) do
    post(
      "/api/integration/#{segment(integration)}/connect/oauth/#{segment(attempt)}/complete",
      %{code: code},
      location: directory
    )
  end

  def cancel_oauth(integration, attempt, directory) do
    request(:delete, "/api/integration/#{segment(integration)}/connect/oauth/#{segment(attempt)}",
      params: [location: directory]
    )
  end

  def remove_credential(credential),
    do: request(:delete, "/api/credential/#{segment(credential)}", [])

  defp connect(integration, kind, attrs, directory),
    do:
      post("/api/integration/#{segment(integration)}/connect/#{kind}", attrs, location: directory)

  defp segment(id), do: URI.encode(to_string(id), &URI.char_unreserved?/1)

  @doc "The server's plugins for a directory: none until opencode has loaded them, providers' plugins among them."
  def plugins(directory), do: get("/api/plugin", location: directory)

  def models(directory, types \\ ["chat"]),
    do: get("/api/model", [location: directory] ++ for(type <- types, do: {:types, type}))

  def create_session(attrs), do: post("/api/session", attrs)

  def get_session(id), do: get("/api/session/#{id}", [])

  def update_session(id, attrs), do: request(:patch, "/api/session/#{id}", json: attrs)

  @page 200

  @doc "Every session on the server, oldest first, read a page at a time."
  def sessions, do: sessions([])

  @doc "The sessions started from `parent` (its subagents), oldest first."
  def child_sessions(parent), do: sessions(parentID: parent)

  defp sessions(filter) do
    with {:ok, sessions, _cursor} <- pages("/api/session", filter, nil), do: {:ok, sessions}
  end

  def active_sessions, do: get("/api/session/active", [])

  @doc "Sends a message; it returns once queued, not when the agent finishes. With the same `id` it is a no-op."
  def prompt(session, attrs), do: post("/api/session/#{session}/prompt", attrs)

  def interrupt(session), do: request(:post, "/api/session/#{session}/interrupt", [])

  def forms(session), do: get("/api/session/#{session}/form", [])

  def reply_form(session, form, answer),
    do: post("/api/session/#{session}/form/#{form}/reply", %{answer: answer})

  @doc "Every message of a session, oldest first."
  def messages(session) do
    with {:ok, messages, _cursor} <- messages_after(session, nil), do: {:ok, messages}
  end

  @doc """
  The messages after `cursor`, oldest first, and the cursor to pass next time for the ones after those. A `nil`
  cursor reads from the start. The cursor is opencode's own, opaque: it marks the last message read.
  """
  def messages_after(session, cursor),
    do: pages("/api/session/#{session}/message", [], cursor)

  # A list read a page at a time, oldest first, by opencode's cursor rules: the first request says the order (and
  # any filter), the next ones only the cursor of the last item read. Answers the items and that cursor. It reads on
  # until a page is empty or the cursor stays: opencode may hand out fewer items a page than asked for.
  defp pages(path, filter, cursor, acc \\ []) do
    params =
      if cursor, do: [cursor: cursor, limit: @page], else: filter ++ [order: "asc", limit: @page]

    case request(:get, path, params: params) do
      {:ok, %{"data" => page} = body} ->
        acc = [page | acc]
        next = get_in(body, ["cursor", "next"]) || cursor

        if page != [] and next != cursor,
          do: pages(path, filter, next, acc),
          else: {:ok, acc |> Enum.reverse() |> Enum.concat(), next}

      {:error, _} = error ->
        error
    end
  end

  @doc "One message of a session, as it is now."
  def message(session, id), do: get("/api/session/#{session}/message/#{id}", [])

  @doc "Input queued for the session that the agent has not read yet."
  def inbox(session), do: get("/api/session/#{session}/inbox", [])

  @doc "Output of a running shell command from byte `cursor` on: `%{\"output\", \"cursor\", ...}`."
  def shell_output(shell, directory, cursor),
    do: get("/api/shell/#{shell}/output", location: directory, cursor: cursor)

  @doc """
  Asks a decision model typed questions about some input; stateless. opencode finds models per directory: without
  one it knows none.
  """
  def decisions(attrs, directory),
    do: post("/api/experimental/generate/decisions", attrs, location: directory)

  @doc "The agents opencode has for a directory: the config's, once it has read it."
  def agents(directory), do: get("/api/agent", location: directory)

  @doc "Options for a streaming `Req` request of the server's event stream (`/api/event`): every session's events."
  def event_request do
    Req.new(
      base_url: base_url(),
      url: "/api/event",
      auth: {:basic, "opencode:" <> password()},
      receive_timeout: :infinity,
      retry: false
    )
  end

  def base_url, do: Keyword.fetch!(config(), :url)
  def password, do: Keyword.fetch!(config(), :password)

  defp get(path, params) do
    case request(:get, path, params: params) do
      {:ok, %{"data" => data}} -> {:ok, data}
      other -> other
    end
  end

  defp post(path, body, params \\ []) do
    case request(:post, path, json: body, params: params) do
      {:ok, %{"data" => data}} -> {:ok, data}
      other -> other
    end
  end

  defp request(method, path, options) do
    options = Keyword.update(options, :params, [], &encode_params/1)

    [
      method: method,
      base_url: base_url(),
      url: path,
      auth: {:basic, "opencode:" <> password()},
      retry: false,
      receive_timeout: 30_000
    ]
    |> Keyword.merge(options)
    |> Keyword.merge(Keyword.get(config(), :req_options, []))
    |> Req.request()
    |> case do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        {:ok, body}

      # opencode's own message when it gives one, the body otherwise.
      {:ok, %Req.Response{status: status, body: %{"message" => message}}} when is_binary(message) ->
        {:error, %Error{status: status, message: message}}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, %Error{status: status, message: inspect(body)}}

      {:error, exception} ->
        {:error, %Error{message: Exception.message(exception)}}
    end
  end

  # The location is a deep object: `location[directory]=/path`.
  defp encode_params(params) do
    Enum.map(params, fn
      {:location, directory} -> {"location[directory]", directory}
      other -> other
    end)
  end

  defp config, do: Application.get_env(:conductor, Conductor.OpenCode, [])
end
