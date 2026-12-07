defmodule Conductor.Repo.Migrations.DropPiTranscripts do
  @moduledoc """
  Deletes the transcript rows the pi runner stored (`pi.*` and `conductor.compaction_status`). The opencode
  transcript view cannot render them, and an old run page would otherwise show a partial conversation.
  The runs and their questions stay.
  """

  use Ecto.Migration

  def up do
    execute "DELETE FROM run_events WHERE kind LIKE 'pi.%' OR kind = 'conductor.compaction_status'"
  end

  def down, do: :ok
end
