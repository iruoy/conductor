defmodule Conductor.Reason do
  @moduledoc "Error reasons worded for people: logs, flashes and a run's error."

  @doc "A reason as text: a string as it is, an exception's message, anything else as Elixir shows it."
  def text(reason) when is_binary(reason), do: reason
  def text(%{__exception__: true} = exception), do: Exception.message(exception)
  def text(reason), do: inspect(reason)
end
