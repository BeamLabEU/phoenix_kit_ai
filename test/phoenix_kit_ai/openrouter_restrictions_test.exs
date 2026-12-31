defmodule PhoenixKitAI.OpenRouterRestrictionsTest do
  @moduledoc """
  An OpenRouter endpoint's provider preferences
  (`provider_settings["provider_preferences"]`: `zdr`, `data_collection`,
  `ignore`…) go out with every kind of request, and no call lifts them.
  The request body is what is checked, on every path that reaches
  OpenRouter.
  """

  use PhoenixKitAI.DataCase, async: false

  alias PhoenixKitAI.Images.ImageModels

  @png <<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A>>
  @restrictions %{
    "zdr" => true,
    "data_collection" => "deny",
    "ignore" => ["novita"],
    "max_price" => %{"prompt" => 1}
  }
  @wav <<"RIFF", 40::little-32, "WAVE", "fmt ", 16::little-32, 1::little-16, 1::little-16,
         16_000::little-32, 32_000::little-32, 2::little-16, 16::little-16, "data", 4::little-32,
         0::32>>
  # What OpenRouter's schema does not list for `/images` and
  # `/audio/transcriptions`, which are not sent it.
  @chat_only ["max_price", "quantizations", "require_parameters"]
  # What a call could try to get around them with.
  @lifting %{zdr: false, data_collection: "allow", ignore: [], max_price: %{prompt: 9}}

  # The paths where a call has preferences of its own, and the option they
  # come in.
  @paths [
    chat: :provider,
    vision: :provider,
    embeddings: :provider,
    speech: :provider,
    image_generation: :provider_routing,
    image_edit: :provider_routing,
    image_generation_by_chat: :provider_routing,
    image_edit_by_chat: :provider_routing
  ]

  setup do
    Application.put_env(:phoenix_kit_ai, :req_options, plug: {Req.Test, __MODULE__}, retry: false)

    {:ok, _} =
      PhoenixKit.Settings.update_json_setting(
        "integration:openrouter:default",
        %{"api_key" => "sk-test-key", "status" => "connected", "provider" => "openrouter"}
      )

    ImageModels.clear()

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_ai, :req_options)
      ImageModels.clear()
    end)

    test_pid = self()

    # One answer that every path reads far enough: only the request matters.
    Req.Test.stub(__MODULE__, fn
      %{method: "GET"} = conn ->
        Req.Test.json(conn, %{"data" => []})

      conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:post, conn.request_path, raw})

        Req.Test.json(conn, %{
          "text" => "Hello.",
          "data" => [%{"b64_json" => Base.encode64(@png), "embedding" => [0.1]}],
          "choices" => [%{"message" => %{"role" => "assistant", "content" => ~s({"text": "Hi"})}}],
          "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1}
        })
    end)

    :ok
  end

  defp endpoint(preferences, attrs \\ %{}) do
    settings = if preferences, do: %{"provider_preferences" => preferences}, else: %{}

    {:ok, ep} =
      PhoenixKitAI.create_endpoint(
        Map.merge(
          %{
            name: "Restricted-#{System.unique_integer([:positive])}",
            provider: "openrouter",
            model: "vendor/model",
            api_key: "sk-test-key",
            provider_settings: settings
          },
          attrs
        )
      )

    ep
  end

  defp call(:chat, ep, opts), do: PhoenixKitAI.ask(ep.uuid, "Hi", opts)
  defp call(:vision, ep, opts), do: PhoenixKitAI.describe_image(ep.uuid, @png, opts)
  defp call(:embeddings, ep, opts), do: PhoenixKitAI.embed(ep.uuid, "Hi", opts)
  defp call(:speech, ep, opts), do: PhoenixKitAI.speak(ep.uuid, "Hi", opts)
  defp call(:image_generation, ep, opts), do: PhoenixKitAI.generate_image(ep.uuid, "A cat", opts)
  defp call(:image_edit, ep, opts), do: PhoenixKitAI.edit_image(ep.uuid, "Bluer", [@png], opts)

  defp call(:image_generation_by_chat, ep, opts),
    do: call(:image_generation, ep, [transport: :chat] ++ opts)

  defp call(:image_edit_by_chat, ep, opts), do: call(:image_edit, ep, [transport: :chat] ++ opts)

  defp path_of(:embeddings), do: "/api/v1/embeddings"
  defp path_of(path) when path in [:image_generation, :image_edit], do: "/api/v1/images"
  defp path_of(_chat), do: "/api/v1/chat/completions"

  # What of the preferences goes to the path's API.
  defp listed(path, prefs) when path in [:image_generation, :image_edit, :transcriptions],
    do: Map.drop(prefs, @chat_only)

  defp listed(_chat, prefs), do: prefs

  # The body the call sent.
  defp body(path, ep, opts \\ []) do
    call(path, ep, opts)
    expected = path_of(path)
    assert_received {:post, ^expected, raw}, "#{path} sent nothing to #{expected}"
    JSON.decode!(raw)
  end

  # The multipart form's `provider` field, JSON text.
  defp form_provider(raw) do
    assert [_, json] = Regex.run(~r/name="provider"\r\n(?:[^\r]+\r\n)*\r\n([^\r]*)\r\n/, raw)
    JSON.decode!(json)
  end

  for {path, option} <- @paths do
    describe "#{path}" do
      test "sends the endpoint's restrictions" do
        assert body(unquote(path), endpoint(@restrictions))["provider"] ==
                 listed(unquote(path), @restrictions)
      end

      test "a call adds its own preferences and cannot lift the endpoint's" do
        own = Map.merge(@lifting, %{sort: "price", ignore: ["other"]})
        sent = body(unquote(path), endpoint(@restrictions), [{unquote(option), own}])

        held = Map.merge(@restrictions, %{"sort" => "price", "ignore" => ["novita", "other"]})
        assert sent["provider"] == listed(unquote(path), held)
      end

      test "without preferences on the endpoint the call's own go out, or nothing" do
        ep = endpoint(nil)
        refute Map.has_key?(body(unquote(path), ep), "provider")

        assert body(unquote(path), ep, [{unquote(option), %{order: ["a"]}}])["provider"] ==
                 %{"order" => ["a"]}
      end
    end
  end

  describe "restrictions the form does not offer" do
    @more_restrictions %{"tee" => true, "enforce_distillable_text" => true}

    test "hold over a call's too, where OpenRouter takes them" do
      lifting = %{tee: false, enforce_distillable_text: false}
      ep = endpoint(@more_restrictions)

      assert body(:chat, ep, provider: lifting)["provider"] == @more_restrictions
      assert body(:speech, ep, provider: lifting)["provider"] == @more_restrictions

      assert body(:image_edit_by_chat, ep, provider_routing: lifting)["provider"] ==
               @more_restrictions

      refute Map.has_key?(body(:image_generation, ep), "provider")
    end
  end

  describe "pictures: provider_routing" do
    test "may be a keyword list, as `provider:` elsewhere" do
      for path <- [:image_generation, :image_edit, :image_edit_by_chat] do
        assert body(path, endpoint(nil), provider_routing: [zdr: true, only: ["a"]])["provider"] ==
                 %{"zdr" => true, "only" => ["a"]}
      end
    end
  end

  describe "pictures: provider_options" do
    test "stay the provider's own options beside the restrictions (images API)" do
      sent =
        body(:image_generation, endpoint(@restrictions),
          provider_options: %{guidance: 3, zdr: false}
        )

      assert sent["provider"] ==
               :image_generation
               |> listed(@restrictions)
               |> Map.put("options", %{"guidance" => 3, "zdr" => false})
    end

    test "stay at the top of a chat body, and a `provider` among them lifts nothing" do
      for lifting <- [%{provider: @lifting}, %{"provider" => nil}, %{provider: "x"}],
          path <- [:image_generation_by_chat, :image_edit_by_chat] do
        options = Map.put(lifting, :seed, 7)
        sent = body(path, endpoint(@restrictions), provider_options: options)

        assert sent["provider"] == @restrictions
        assert sent["seed"] == 7
      end

      sent =
        body(:image_edit_by_chat, endpoint(nil),
          provider_routing: %{sort: "price", order: ["a"]},
          provider_options: %{provider: %{order: ["b"]}}
        )

      assert sent["provider"] == %{"sort" => "price", "order" => ["b"]}
    end
  end

  describe "transcription" do
    test "the chat path sends the restrictions" do
      PhoenixKitAI.transcribe(endpoint(@restrictions).uuid, @wav)

      assert_received {:post, "/api/v1/chat/completions", raw}
      assert JSON.decode!(raw)["provider"] == @restrictions
    end

    test "the transcriptions path sends them as JSON in the form's `provider` field" do
      assert {:ok, %{text: "Hello."}} =
               PhoenixKitAI.transcribe(endpoint(@restrictions).uuid, @wav,
                 transport: :transcriptions
               )

      assert_received {:post, "/api/v1/audio/transcriptions", raw}
      assert form_provider(raw) == listed(:transcriptions, @restrictions)
    end

    test "a call adds its own preferences on both paths and cannot lift the endpoint's" do
      own = Map.merge(@lifting, %{order: ["a"], ignore: ["other"]})
      held = Map.merge(@restrictions, %{"order" => ["a"], "ignore" => ["novita", "other"]})

      PhoenixKitAI.transcribe(endpoint(@restrictions).uuid, @wav, provider: own)
      assert_received {:post, "/api/v1/chat/completions", raw}
      assert JSON.decode!(raw)["provider"] == held

      PhoenixKitAI.transcribe(endpoint(@restrictions).uuid, @wav,
        provider: own,
        transport: :transcriptions
      )

      assert_received {:post, "/api/v1/audio/transcriptions", raw}
      assert form_provider(raw) == listed(:transcriptions, held)
    end

    test "and no such field without preferences" do
      PhoenixKitAI.transcribe(endpoint(nil).uuid, @wav, transport: :transcriptions)

      assert_received {:post, "/api/v1/audio/transcriptions", raw}
      refute raw =~ ~s(name="provider")
    end
  end

  describe "keys OpenRouter lists for chat and embeddings only" do
    @more %{
      "zdr" => true,
      "sort" => "price",
      "require_parameters" => true,
      "quantizations" => ["fp8"],
      "max_price" => %{"prompt" => 1}
    }

    test "go out with speech and pictures over chat" do
      assert body(:image_edit_by_chat, endpoint(@more))["provider"] == @more
      assert body(:speech, endpoint(@more))["provider"] == @more
    end

    test "do not go to the images and transcriptions APIs, from the endpoint or the call" do
      for path <- [:image_generation, :image_edit],
          {stored, own} <- [{@more, %{}}, {%{"zdr" => true}, @more}] do
        assert body(path, endpoint(stored), provider_routing: own)["provider"] ==
                 %{"zdr" => true, "sort" => "price"}
      end

      PhoenixKitAI.transcribe(endpoint(@more).uuid, @wav, transport: :transcriptions)
      assert_received {:post, "/api/v1/audio/transcriptions", raw}
      assert form_provider(raw) == %{"zdr" => true}
    end
  end

  describe "another provider's endpoint" do
    test "is sent no `provider`, whatever its settings hold" do
      ep = endpoint(@restrictions, %{provider: "mistral", model: "some-model"})

      PhoenixKitAI.generate_image(ep.uuid, "A cat", provider_routing: %{order: ["a"]})
      assert_received {:post, _path, raw}
      refute Map.has_key?(JSON.decode!(raw), "provider")

      PhoenixKitAI.edit_image(ep.uuid, "Bluer", [@png], provider_routing: %{order: ["a"]})
      assert_received {:post, _path, raw}
      refute Map.has_key?(JSON.decode!(raw), "provider")

      PhoenixKitAI.speak(ep.uuid, "Hi", provider: %{order: ["a"]})
      assert_received {:post, _path, raw}
      refute Map.has_key?(JSON.decode!(raw), "provider")

      PhoenixKitAI.transcribe(ep.uuid, @wav, transport: :transcriptions)
      assert_received {:post, _path, raw}
      refute raw =~ ~s(name="provider")
    end

    test "a gateway a host gave the OpenRouter adapter keeps sending the call's routing alone" do
      Application.put_env(:phoenix_kit_ai, :provider_adapters, %{
        "mistral" => PhoenixKitAI.Providers.OpenRouter
      })

      on_exit(fn -> Application.delete_env(:phoenix_kit_ai, :provider_adapters) end)
      ep = endpoint(@restrictions, %{provider: "mistral", model: "some-model"})

      for transport <- [nil, :chat] do
        PhoenixKitAI.generate_image(ep.uuid, "A cat",
          transport: transport,
          provider_routing: %{order: ["a"]}
        )

        assert_received {:post, _path, raw}
        assert JSON.decode!(raw)["provider"] == %{"order" => ["a"]}
      end
    end
  end
end
