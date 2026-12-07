defmodule Conductor.Runs.Changes.WithdrawOpenQuestions do
  @moduledoc """
  A run that stops working (settled, aborted or failed) withdraws the questions it left open: nobody can answer
  them any more, and the run page offers Continue instead. A message that continues the run is the answer now.
  """
  use Ash.Resource.Change
  require Ash.Query

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, run ->
      Conductor.Runs.Question
      |> Ash.Query.filter(run_id == ^run.id and is_nil(answered_at))
      # Streamed one by one, so each sends its withdrawal to the run page.
      |> Ash.bulk_destroy!(:destroy, %{}, strategy: :stream, notify?: true, return_errors?: true)

      {:ok, run}
    end)
  end

  # The withdrawal runs after the update, however the update itself is done.
  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}
end
