defmodule Conductor.OpenCode.Integrations do
  @moduledoc """
  The providers Conductor's opencode can use, and their logins, as `/config` shows and changes them.

  opencode calls a provider an integration. Each has authentication methods:

  - `key`: an API key, sometimes with a few fields first (an Azure resource name);
  - `oauth`: a sign-in in the browser (ChatGPT, an OpenCode account), with a link and instructions, finished by
    opencode itself or with a code the provider shows;
  - `external`: credentials another tool keeps, such as Claude Code's login for Claude Agent;
  - `env`: environment variables, which opencode reads from the environment Conductor starts it with.

  A connection is a stored credential, or an environment variable opencode found. Secrets never leave opencode:
  the integration list holds none.
  """
  alias Conductor.OpenCode.{Client, Server}

  @doc """
  Every integration, by name: `%{"id", "name", "methods", "connections"}` as opencode lists them, and
  `"connected"` when it has a connection.
  """
  def list do
    with {:ok, integrations} <- Client.integrations(Server.data_dir()) do
      {:ok,
       integrations
       |> Enum.map(&Map.put(&1, "connected", (&1["connections"] || []) != []))
       |> Enum.sort_by(&String.downcase(&1["name"] || &1["id"]))}
    end
  end

  @doc """
  Connects `integration` by `method` (one of its methods), with `fields` (the method's form answers) and, for a key,
  `key`. An OAuth method answers `{:oauth, attempt}`, a sign-in to finish in the browser; the others `:ok`.
  """
  def connect(integration, method, fields, key \\ nil)

  def connect(integration, %{"type" => "key"}, fields, key) do
    attrs = %{key: key, answer: answer(fields)}
    result(Client.connect_key(integration, attrs, Server.data_dir()))
  end

  def connect(integration, %{"type" => "external", "id" => id}, fields, _key) do
    attrs = %{methodID: id, answer: answer(fields)}
    result(Client.connect_external(integration, attrs, Server.data_dir()))
  end

  def connect(integration, %{"type" => "oauth", "id" => id}, fields, _key) do
    attrs = %{methodID: id, answer: answer(fields)}

    case Client.start_oauth(integration, attrs, Server.data_dir()) do
      {:ok, %{"data" => %{"attemptID" => _} = attempt}} -> {:oauth, attempt}
      {:ok, %{"attemptID" => _} = attempt} -> {:oauth, attempt}
      {:ok, other} -> {:error, "opencode started no sign-in: #{inspect(other)}"}
      error -> error
    end
  end

  def connect(_integration, method, _fields, _key),
    do: {:error, "this method cannot be used here: #{inspect(method["type"])}"}

  @doc """
  Where an OAuth sign-in stands: `:pending`, `:complete`, `{:failed, message}`, or `{:unknown, reason}` when
  opencode could not be asked (it may be restarting): ask again, until the sign-in expires.
  """
  def oauth_status(integration, attempt) do
    case Client.oauth_status(integration, attempt, Server.data_dir()) do
      {:ok, %{"status" => "complete"}} -> :complete
      {:ok, %{"status" => "failed"} = status} -> {:failed, status["message"] || "sign-in failed"}
      {:ok, %{"status" => _}} -> :pending
      # opencode no longer has the sign-in: it was cancelled, expired, or went with a restart.
      {:error, "opencode HTTP 404" <> _} -> {:failed, "opencode no longer has this sign-in"}
      {:error, reason} -> {:unknown, reason}
    end
  end

  @doc "Whether a sign-in opencode started (`attemptID`, `time.expires` in milliseconds) has expired by now."
  def expired?(%{"time" => %{"expires" => expires}}) when is_number(expires),
    do: System.system_time(:millisecond) > expires

  def expired?(_attempt), do: false

  @doc "Finishes an OAuth sign-in with the code the provider showed, or the address the browser ended on."
  def complete_oauth(integration, attempt, code),
    do: result(Client.complete_oauth(integration, attempt, code, Server.data_dir()))

  def cancel_oauth(integration, attempt),
    do: result(Client.cancel_oauth(integration, attempt, Server.data_dir()))

  def remove(credential), do: result(Client.remove_credential(credential))

  @doc "The methods `/config` can connect with: all but environment variables, which are set outside it."
  def methods(%{"methods" => methods}), do: Enum.reject(methods, &(&1["type"] == "env"))

  @doc "The environment variables an integration reads its key from."
  def env_names(%{"methods" => methods}),
    do: Enum.flat_map(methods, &if(&1["type"] == "env", do: &1["names"] || [], else: []))

  @doc "A method's name for people: its label, else what kind of login it is."
  def method_label(%{"label" => label}) when is_binary(label) and label != "", do: label
  def method_label(%{"type" => "key"}), do: "API key"
  def method_label(%{"type" => "oauth"}), do: "Sign in"
  def method_label(%{"type" => "external"}), do: "External login"
  def method_label(%{"type" => type}), do: type

  # A form's answers without the fields left empty; none at all when there is nothing to answer.
  defp answer(fields) do
    answer =
      for {key, value} <- fields || %{}, value not in [nil, ""], into: %{}, do: {key, value}

    if answer == %{}, do: nil, else: answer
  end

  defp result({:ok, _}), do: :ok
  defp result({:error, _} = error), do: error
end
