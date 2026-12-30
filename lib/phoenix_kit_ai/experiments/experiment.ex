defmodule PhoenixKitAI.Experiments.Experiment do
  @moduledoc """
  One Lab item (a run or a chat): what was asked (`input`: system prompt, message,
  output mode, schema or criteria, sampling), the files it carried
  (`attachments`, copies in the "AI Lab" storage library), the models
  asked (`targets`), and a label, note and star for finding it again.
  `parent_uuid` is the experiment it was edited from.
  """
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  import Ecto.Changeset

  @primary_key {:uuid, UUIDv7, autogenerate: true}
  @timestamps_opts [type: :naive_datetime]

  schema "phoenix_kit_ai_experiments" do
    field(:kind, :string, default: "compose")
    field(:label, :string)
    field(:note, :string)
    field(:starred, :boolean, default: false)
    field(:parent_uuid, UUIDv7)
    field(:user_uuid, UUIDv7)
    field(:input, :map, default: %{})
    field(:attachments, {:array, :map}, default: [])
    field(:targets, {:array, :map}, default: [])
    field(:status, :string, default: "running")
    field(:total_cost, :decimal)

    has_many(:results, PhoenixKitAI.Experiments.Result,
      foreign_key: :experiment_uuid,
      references: :uuid,
      preload_order: [asc: :position]
    )

    timestamps()
  end

  def changeset(experiment, attrs) do
    experiment
    |> cast(attrs, [
      :kind,
      :label,
      :note,
      :starred,
      :parent_uuid,
      :user_uuid,
      :input,
      :attachments,
      :targets,
      :status,
      :total_cost
    ])
    |> update_change(:label, &blank_nil/1)
    |> update_change(:note, &blank_nil/1)
    |> validate_length(:label, max: 200)
    |> validate_length(:note, max: 5000)
    |> validate_inclusion(:status, ["running", "done"])
  end

  defp blank_nil(nil), do: nil

  defp blank_nil(s) do
    case String.trim(s) do
      "" -> nil
      t -> t
    end
  end
end
