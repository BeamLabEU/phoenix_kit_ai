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

  describe "through the real call path (stubbed provider)" do
    setup do
      PhoenixKitAI.enable_system()
      PhoenixKitAI.RequestCache.clear()

      Application.put_env(:phoenix_kit_ai, :req_options,
        plug: {Req.Test, __MODULE__},
        retry: false
      )

      on_exit(fn -> Application.delete_env(:phoenix_kit_ai, :req_options) end)
      :ok
    end

    test "a text answer and a JSON answer are kept as answers, with their usage row" do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        content =
          if body =~ "response_format" or body =~ "JSON",
            do: ~s({"score": 7, "style": "street"}),
            else: "hello"

        Req.Test.json(conn, %{
          "choices" => [%{"message" => %{"role" => "assistant", "content" => content}}],
          "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5, "cost" => 0.0004}
        })
      end)

      e = endpoint()

      {:ok, text} =
        Experiments.run(%{input: %{"message" => "Hi"}, targets: [%{endpoint_uuid: e.uuid}]},
          sync: true
        )

      assert [%{status: "ok", output: "hello", request_uuid: row}] = text.results
      assert is_binary(row)

      {:ok, json} =
        Experiments.run(
          %{input: %{"message" => "Rate", "mode" => "json"}, targets: [%{endpoint_uuid: e.uuid}]},
          sync: true
        )

      assert [%{status: "ok", output_json: %{"score" => 7, "style" => "street"}}] = json.results
      assert Experiments.table_keys(json.results) |> Enum.sort() == ["score", "style"]
    end
  end

  test "a model whose call crashes or exits is that model's error; the experiment finishes" do
    e = endpoint()

    call = fn _exp, r, _media ->
      case r.model do
        "x/exit" -> exit(:boom)
        "x/raise" -> raise "secret answer text"
        m -> {:ok, %{output: m}}
      end
    end

    {:ok, exp} =
      Experiments.run(
        %{
          input: %{"message" => "hi"},
          targets: [
            %{endpoint_uuid: e.uuid, model: "x/exit"},
            %{endpoint_uuid: e.uuid, model: "x/raise"},
            %{endpoint_uuid: e.uuid, model: "x/fine"}
          ]
        },
        sync: true,
        call: call
      )

    assert exp.status == "done"
    assert [%{status: "error"} = a, %{status: "error"} = b, %{status: "ok"}] = exp.results
    refute a.error["message"] =~ "boom"
    refute b.error["message"] =~ "secret"
  end

  test "an abandoned running experiment is finished" do
    e = endpoint()

    {:ok, exp} =
      Experiments.run(%{input: %{"message" => "hi"}, targets: [%{endpoint_uuid: e.uuid}]},
        sync: true,
        call: &fake/3
      )

    PhoenixKit.RepoHelper.repo().update_all(
      Ecto.Query.from(x in PhoenixKitAI.Experiments.Experiment, where: x.uuid == ^exp.uuid),
      set: [status: "running", updated_at: ~N[2020-01-01 00:00:00]]
    )

    Experiments.finish_abandoned()
    assert Experiments.get(exp.uuid).status == "done"
  end

  test "get/1 takes junk without raising" do
    assert Experiments.get("not-a-uuid") == nil
    assert Experiments.get(nil) == nil
  end

  test "a document whose bytes start with http stays a document" do
    assert %{"type" => "file"} = Parts.media("https://example.org\nnotes", "text/plain", "n.txt")
    assert %{"type" => "image_url"} = Parts.media({:url, "https://x.test/a.jpg"}, "image/jpeg")

    assert %{"type" => "image_url", "image_url" => %{"url" => "https://x.test/a.jpg"}} =
             Parts.media("https://x.test/a.jpg", "image/jpeg")
  end

  test "a cost that isn't a finite amount is not kept" do
    e = endpoint()

    {:ok, exp} =
      Experiments.run(%{input: %{"message" => "hi"}, targets: [%{endpoint_uuid: e.uuid}]},
        sync: true,
        call: fn _, _, _ -> {:ok, %{output: "x", cost: "NaN"}} end
      )

    assert [%{status: "ok", cost: nil}] = exp.results
    assert Decimal.equal?(exp.total_cost, 0)
  end

  test "copy_in takes junk ids as not found" do
    scope = PhoenixKit.Users.Auth.Scope.for_user(nil)
    assert {:error, :file_not_found} = PhoenixKitAI.Experiments.Files.copy_in("not-a-uuid", scope)
    assert {:error, :file_not_found} = PhoenixKitAI.Experiments.Files.copy_in(nil, scope)
  end
end
