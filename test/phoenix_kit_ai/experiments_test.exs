defmodule PhoenixKitAI.ExperimentsTest do
  use PhoenixKitAI.DataCase, async: false

  alias PhoenixKitAI.{Experiments, MessageParts, Parts}
  alias PhoenixKitAI.Experiments.Experiment

  defp endpoint(attrs \\ %{}) do
    {:ok, e} =
      PhoenixKitAI.create_endpoint(
        Map.merge(
          %{
            name: "E#{System.unique_integer([:positive])}",
            provider: "openrouter",
            model: "x/model-a",
            api_key: "sk-or-v1-test"
          },
          attrs
        )
      )

    e
  end

  # A stand-in for the AI call: answers by the model's name.
  defp fake(exp, r, _media) do
    case r.model do
      "x/broken" ->
        {:error, {:api_error, 500}}

      m ->
        {:ok,
         %{
           output: "#{m}: #{exp.input["message"]}",
           json: %{"score" => String.length(m)},
           cost: Decimal.new("0.001")
         }}
    end
  end

  test "one input goes to every model; each answers or fails on its own" do
    e = endpoint()

    {:ok, exp} =
      Experiments.run(
        %{
          input: %{"message" => "Rate it", "mode" => "json"},
          targets: [
            %{endpoint_uuid: e.uuid},
            %{endpoint_uuid: e.uuid, model: "x/broken"},
            %{endpoint_uuid: e.uuid, model: "y/other-model"}
          ],
          label: "first try"
        },
        sync: true,
        call: &fake/3
      )

    assert exp.status == "done"
    assert [a, b, c] = exp.results
    assert {a.status, a.model, a.output} == {"ok", "x/model-a", "x/model-a: Rate it"}
    assert b.status == "error" and b.error["message"] =~ ""
    assert c.output_json == %{"score" => 13}
    assert Decimal.equal?(exp.total_cost, Decimal.new("0.002"))
    assert Experiments.table_keys(exp.results) == ["score"]
    assert Experiments.table_value(c, "score") == 13
  end

  test "a deleted or switched-off endpoint is skipped, the run still finishes" do
    e = endpoint(%{enabled: false})

    {:ok, exp} =
      Experiments.run(%{input: %{"message" => "hi"}, targets: [%{endpoint_uuid: e.uuid}]},
        sync: true,
        call: &fake/3
      )

    assert [%{status: "skipped", error: %{"message" => "The endpoint is switched off"}}] =
             exp.results
  end

  test "nothing to send or nobody to ask is refused" do
    e = endpoint()

    assert {:error, :empty_input} =
             Experiments.run(%{input: %{"message" => " "}, targets: [%{endpoint_uuid: e.uuid}]})

    assert {:error, :no_models} = Experiments.run(%{input: %{"message" => "hi"}, targets: []})
  end

  test "rerun makes a child with the changes; history lists, searches and stars" do
    e = endpoint()

    {:ok, exp} =
      Experiments.run(
        %{input: %{"message" => "cats"}, targets: [%{endpoint_uuid: e.uuid}], label: "Cats"},
        sync: true,
        call: &fake/3
      )

    {:ok, child} =
      Experiments.rerun(
        exp,
        %{
          "input" => %{"message" => "dogs"},
          "targets" => [%{"endpoint_uuid" => e.uuid, "model" => "z/new"}]
        },
        sync: true,
        call: &fake/3
      )

    assert child.parent_uuid == exp.uuid
    assert hd(child.results).output == "z/new: dogs"
    assert [%Experiment{uuid: uuid}] = Experiments.children(exp)
    assert uuid == child.uuid

    {:ok, _} = Experiments.update_meta(exp, %{"starred" => true, "note" => "the good one"})
    assert [%{uuid: starred}] = Experiments.list(starred: true)
    assert starred == exp.uuid
    assert [%{uuid: found}] = Experiments.list(q: "dogs")
    assert found == child.uuid
    assert length(Experiments.list(q: "Cats")) == 2
  end

  test "parts carry each kind of media; stored messages keep only sizes" do
    assert %{"type" => "image_url"} = Parts.media("jpg", "image/jpeg")

    assert %{"type" => "input_audio", "input_audio" => %{"format" => "mp3"}} =
             Parts.media("mp3", "audio/mpeg")

    assert %{"type" => "file", "file" => %{"filename" => "a.pdf"}} =
             Parts.media("pdf", "application/pdf", "a.pdf")

    video = Parts.media(:binary.copy("v", 3000), "video/mp4")
    assert video["type"] == "video_url"

    [stored] =
      MessageParts.stored([%{"role" => "user", "content" => [Parts.text("watch"), video]}])

    [_, part] = stored["content"]

    assert part == %{
             "type" => "video_url",
             "video_url" => %{"bytes" => 3000, "content_type" => "video/mp4", "omitted" => true}
           }

    assert PhoenixKitAI.Guard.implied_needs(:complete, [], [
             %{"role" => "user", "content" => [video]}
           ]) == [:video_input]
  end
end
