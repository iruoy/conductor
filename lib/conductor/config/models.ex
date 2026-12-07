defmodule Conductor.Config.Models do
  @moduledoc """
  The model of each role (`head`, `low`, `medium`, `high`), persisted as a string-keyed JSON map of opencode model
  references: `%{"providerID" => _, "id" => _}`, with `"variant"` when one is chosen (without one, the model runs
  at opencode's default for it).

  A stored choice in another shape, such as the pi runner's `provider`/`modelId`, is dropped when read: its provider
  names do not map onto opencode's, so the role has no model until one is chosen again.
  """
  use Ash.Type

  @impl true
  def storage_type(_), do: :map

  @impl true
  def cast_input(nil, _), do: {:ok, nil}

  def cast_input(models, _) when is_map(models), do: {:ok, normalize(models)}
  def cast_input(_, _), do: :error

  @impl true
  def cast_stored(nil, _), do: {:ok, nil}
  def cast_stored(models, _) when is_map(models), do: {:ok, normalize(models)}
  def cast_stored(_, _), do: :error

  defp normalize(models) do
    for {role, choice} <- models,
        role in Conductor.Config.Settings.roles(),
        is_map(choice),
        choice["providerID"] not in [nil, ""],
        choice["id"] not in [nil, ""],
        into: %{} do
      {role,
       Map.take(choice, ["providerID", "id", "variant"])
       |> Map.reject(fn {_, value} -> value in [nil, ""] end)}
    end
  end

  @impl true
  def dump_to_native(value, _), do: {:ok, value}
end
