defmodule Conductor.Runs.Event do
  @moduledoc """
  A persisted transcript item of one conversation of a run.

  A conversation is an opencode session (`conversation` = its session id; the head and each subagent have one) or
  `"conductor"` for Conductor's own notes. Agent items are opencode messages as the server returns them (`entry` =
  message id, `kind` = message type such as `user`, `assistant` or `idle`, `position` = creation time in ms), with
  a tool call's result inside its call. Conductor adds its own `conductor.note` items.
  Upserted, so a message that changes (an answer streaming, a call finishing) and replays after a restart are
  harmless.
  """
  use Ash.Resource,
    domain: Conductor.Runs,
    data_layer: AshPostgres.DataLayer

  postgres do
    table "run_events"
    repo Conductor.Repo

    references do
      reference :run, on_delete: :delete
    end
  end

  actions do
    defaults [:read]

    create :create do
      primary? true
      accept [:run_id, :conversation, :role, :entry, :position, :kind, :payload]
      upsert? true
      upsert_identity :run_id_conversation_entry
      upsert_fields [:payload, :kind, :position, :role]
    end
  end

  attributes do
    integer_primary_key :id

    attribute :conversation, :string,
      allow_nil?: false,
      public?: true,
      constraints: [trim?: false, allow_empty?: false]

    attribute :role, :string,
      allow_nil?: false,
      public?: true,
      constraints: [trim?: false, allow_empty?: true]

    attribute :entry, :string,
      allow_nil?: false,
      public?: true,
      constraints: [trim?: false, allow_empty?: true]

    attribute :position, :integer, public?: true

    attribute :kind, :string,
      allow_nil?: false,
      public?: true,
      constraints: [trim?: false, allow_empty?: true]

    attribute :payload, :map, allow_nil?: false, public?: true
  end

  relationships do
    belongs_to :run, Conductor.Runs.Run do
      attribute_type :string
      allow_nil? false
      public? true
    end
  end

  identities do
    identity :run_id_conversation_entry, [:run_id, :conversation, :entry]
  end
end
