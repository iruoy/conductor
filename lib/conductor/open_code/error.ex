defmodule Conductor.OpenCode.Error do
  @moduledoc """
  A failed opencode request: the HTTP `status` opencode answered with, or `nil` when it could not be reached, and
  opencode's message (or the transport's). Callers match on the status rather than on wording.
  """
  defexception [:status, :message]

  @impl true
  def message(%{status: nil, message: message}), do: message
  def message(%{status: status, message: message}), do: "opencode HTTP #{status}: #{message}"
end
