defmodule Conductor.Repo.Migrations.DropPiTranscripts do
  @moduledoc """
  Deletes the transcript rows the pi runner stored (`pi.*` and `conductor.compaction_status`). The opencode
  transcript view cannot render them, and an old run page would otherwise show a partial conversation.
  The runs and their questions stay.

  Conductor's own notes move from pi's conversation `0` to `conductor`, where the opencode runner writes them, so a
  run from before shows one Conductor conversation. A note the run has there already is kept instead.
  """

  use Ecto.Migration

  def up do
    execute "DELETE FROM run_events WHERE kind LIKE 'pi.%' OR kind = 'conductor.compaction_status'"

    execute """
    UPDATE run_events AS e SET conversation = 'conductor'
    WHERE e.conversation = '0' AND e.kind = 'conductor.note' AND NOT EXISTS (
      SELECT 1 FROM run_events AS o
      WHERE o.run_id = e.run_id AND o.conversation = 'conductor' AND o.entry = e.entry
    )
    """

    execute "DELETE FROM run_events WHERE conversation = '0' AND kind = 'conductor.note'"
  end

  def down, do: :ok
end
