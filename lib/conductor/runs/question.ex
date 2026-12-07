defmodule Conductor.Runs.Question do
  @moduledoc """
  A question the agent asked a human, and its answer once given.

  Most questions are opencode forms (`form`: the form as opencode sends it, with its fields, options and whether a
  field takes a custom answer); `text` is the form as plain text. A question Conductor asks itself, when the agent
  ends without a verdict, has no form. `answer` is the answer as text; for a form, one `title: value` line per
  field.
  """
  use Ash.Resource,
    domain: Conductor.Runs,
    data_layer: AshPostgres.DataLayer,
    notifiers: [Conductor.Runs.Notifier]

  postgres do
    table "questions"
    repo Conductor.Repo

    references do
      reference :run, on_delete: :delete
    end
  end

  actions do
    defaults [:read, :destroy, update: [:answer, :answered_at]]

    create :create do
      primary? true
      accept [:run_id, :qid, :text, :form]
      upsert? true
      upsert_identity :run_id_qid
      upsert_fields []
    end
  end

  attributes do
    integer_primary_key :id

    attribute :qid, :string,
      allow_nil?: false,
      public?: true,
      constraints: [trim?: false, allow_empty?: true]

    attribute :text, :string,
      allow_nil?: false,
      public?: true,
      constraints: [trim?: false, allow_empty?: true]

    attribute :form, :map, public?: true
    attribute :answer, :string, public?: true, constraints: [trim?: false, allow_empty?: true]
    attribute :answered_at, :utc_datetime, public?: true
    create_timestamp :inserted_at, type: :utc_datetime
  end

  relationships do
    belongs_to :run, Conductor.Runs.Run do
      attribute_type :string
      allow_nil? false
      public? true
    end
  end

  identities do
    identity :run_id_qid, [:run_id, :qid]
  end
end
