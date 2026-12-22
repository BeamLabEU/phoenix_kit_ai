defmodule PhoenixKitAI.Experiments.Result do
  @moduledoc "One model's answer in an experiment."
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  import Ecto.Changeset

  @primary_key {:uuid, UUIDv7, autogenerate: true}
  @timestamps_opts [type: :naive_datetime]

  schema "phoenix_kit_ai_experiment_results" do
    field(:experiment_uuid, UUIDv7)
    field(:position, :integer, default: 0)
    field(:endpoint_uuid, UUIDv7)
    field(:endpoint_name, :string)
    field(:model, :string)
    field(:status, :string, default: "pending")
    field(:output, :string)
    field(:output_json, :map)
    field(:error, :map)
    field(:request_uuid, UUIDv7)
    field(:cost, :decimal)
    field(:latency_ms, :integer)
    field(:input_tokens, :integer)
    field(:output_tokens, :integer)

    timestamps()
  end

  @fields [
    :experiment_uuid,
    :position,
    :endpoint_uuid,
    :endpoint_name,
    :model,
    :status,
    :output,
    :output_json,
    :error,
    :request_uuid,
    :cost,
    :latency_ms,
    :input_tokens,
    :output_tokens
  ]

  def changeset(result, attrs) do
    result
    |> cast(attrs, @fields)
    |> update_change(:model, &(&1 && String.slice(&1, 0, 255)))
    |> update_change(:endpoint_name, &(&1 && String.slice(&1, 0, 255)))
    |> validate_inclusion(:status, ["pending", "running", "ok", "error", "skipped"])
  end
end
