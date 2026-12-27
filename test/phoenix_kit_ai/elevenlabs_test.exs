defmodule PhoenixKitAI.ElevenLabsTest do
  @moduledoc """
  `PhoenixKitAI.speak/3` on an ElevenLabs endpoint: what is sent, how the
  answer and the refusals are read, what the call is priced at. The error
  bodies are the ones the live API gives. All HTTP is stubbed.
  """

  use PhoenixKitAI.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias PhoenixKitAI.{Endpoint, Errors, Limiter, ProviderError, Request, TtsPricing}
  alias PhoenixKitAI.Providers.ElevenLabs
  alias PhoenixKitAI.Test.Repo, as: TestRepo
  alias PhoenixKitAI.Web.Lab

  @audio <<0x49, 0x44, 0x33, 0x04, 0x00, 0x22, 0xFF>>
  @key "sk_elevenlabs-canary-key"

  setup do
    PhoenixKitAI.RequestCache.clear()
    Application.put_env(:phoenix_kit_ai, :req_options, plug: {Req.Test, __MODULE__}, retry: false)

    on_exit(fn ->
      PhoenixKitAI.RequestCache.clear()
      Application.delete_env(:phoenix_kit_ai, :req_options)
    end)

    :ok
  end

  defp endpoint(attrs \\ %{}) do
    {:ok, endpoint} =
      PhoenixKitAI.create_endpoint(
        Map.merge(
          %{
            name: "EL-#{System.unique_integer([:positive])}",
            provider: "elevenlabs",
            model: "eleven_v4",
            api_key: @key
          },
          attrs
        )
      )

    endpoint
  end

  # Answers every request and reports each to the test.
  defp stub(status, body, headers \\ []) do
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      sent = if raw == "", do: nil, else: JSON.decode!(raw)
      send(test_pid, {:sent, conn, sent})

      conn = Enum.reduce(headers, conn, fn {k, v}, c -> Plug.Conn.put_resp_header(c, k, v) end)

      if is_binary(body) do
        conn
        |> Plug.Conn.put_resp_content_type("audio/mpeg", nil)
        |> Plug.Conn.send_resp(status, body)
      else
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(status, JSON.encode!(body))
      end
    end)
  end

  defp refusal(detail), do: %{"detail" => detail}

  defp sent_body(endpoint, opts) do
    assert {:ok, _} =
             PhoenixKitAI.speak(endpoint, "le genou", Keyword.put_new(opts, :voice_id, "v1"))

    assert_received {:sent, _conn, body}
    body
  end

  defp row(endpoint),
    do: TestRepo.one!(from(r in Request, where: r.endpoint_uuid == ^endpoint.uuid))

  describe "the request" do
    for model <- ~w(eleven_v4 eleven_v4_turbo eleven_v3 eleven_flash_v2_5) do
      test "#{model}: URL, header and body" do
        stub(200, @audio)

        assert {:ok, %{audio: @audio, format: "mp3", timestamps: nil}} =
                 PhoenixKitAI.speak(endpoint(%{model: unquote(model)}), "vingt-deux",
                   voice_id: "v1",
                   language: "fr-FR",
                   seed: 7
                 )

        assert_received {:sent, conn, body}
        assert conn.host == "api.elevenlabs.io"
        assert conn.request_path == "/v1/text-to-speech/v1"
        assert conn.query_string == "output_format=mp3_44100_128"
        assert Plug.Conn.get_req_header(conn, "xi-api-key") == [@key]
        assert Plug.Conn.get_req_header(conn, "authorization") == []

        assert body == %{
                 "text" => "vingt-deux",
                 "model_id" => unquote(model),
                 "language_code" => "fr",
                 "seed" => 7
               }
      end
    end

    test "eleven_multilingual_v2 is not sent a language" do
      stub(200, @audio)

      assert sent_body(endpoint(%{model: "eleven_multilingual_v2"}), language: "fr") ==
               %{"text" => "le genou", "model_id" => "eleven_multilingual_v2"}
    end

    test "the language alone is sent, and nothing for automatic detection" do
      stub(200, @audio)
      ep = endpoint()

      for {given, code} <- [{"pt_BR", "pt"}, {" FR ", "fr"}, {"ace", "ace"}],
          do: assert(sent_body(ep, language: given)["language_code"] == code)

      for given <- ["auto", "", nil],
          do: refute(is_map_key(sent_body(ep, language: given), "language_code"))
    end

    test "voice settings are passed on, :speed among them, and instructions never" do
      stub(200, @audio)
      ep = endpoint()

      body = sent_body(ep, voice_settings: %{stability: 0.4}, speed: 0.9, instructions: "Slowly")
      assert body["voice_settings"] == %{"stability" => 0.4, "speed" => 0.9}
      refute is_map_key(body, "instructions")

      # A speed in the settings is the more specific one.
      assert sent_body(ep, voice_settings: [speed: 1.1, style: nil], speed: 0.9)[
               "voice_settings"
             ] == %{"speed" => 1.1}

      refute is_map_key(sent_body(ep, []), "voice_settings")
    end

    test "other formats, and ElevenLabs' own names for them" do
      stub(200, @audio)
      ep = endpoint()

      for {given, output_format, format} <- [
            {"opus", "opus_48000_128", "opus"},
            {"wav", "wav_24000", "wav"},
            {"mp3_44100_192", "mp3_44100_192", "mp3"}
          ] do
        assert {:ok, %{format: ^format}} =
                 PhoenixKitAI.speak(ep, "hi", voice: "v1", response_format: given)

        assert_received {:sent, conn, _body}
        assert conn.query_string == "output_format=#{output_format}"
      end
    end

    test "an unusable format or settings is refused without a request" do
      stub(200, @audio)
      ep = endpoint()

      for opts <- [[response_format: "flac"], [response_format: "a&b=c"], [voice_settings: "x"]] do
        assert {:error, {:unsupported_option, _, _}} =
                 PhoenixKitAI.speak(ep, "hi", [voice: "v1"] ++ opts)
      end

      refute_received {:sent, _, _}
    end

    test "an endpoint on a regional address uses it" do
      stub(200, @audio)
      sent = endpoint(%{base_url: "https://api.eu.residency.elevenlabs.io/v1/"})
      assert {:ok, _} = PhoenixKitAI.speak(sent, "hi", voice: "v1")
      assert_received {:sent, %{host: "api.eu.residency.elevenlabs.io"} = conn, _}
      assert conn.request_path == "/v1/text-to-speech/v1"
    end
  end

  describe "the voice" do
    test "voice_id, then voice, then the endpoint's default" do
      stub(200, @audio)
      ep = endpoint(%{provider_settings: %{"voice" => "stored"}})

      for {opts, voice} <- [
            {[voice_id: "a", voice: "b"], "a"},
            {[voice: "b"], "b"},
            {[], "stored"},
            {[voice: nil, voice_id: " "], "stored"}
          ] do
        assert {:ok, _} = PhoenixKitAI.speak(ep, "hi", opts)
        assert_received {:sent, conn, _}
        assert conn.request_path == "/v1/text-to-speech/#{voice}"
      end
    end

    test "with none, a clear error and no request" do
      stub(200, @audio)
      assert {:error, :voice_required} = PhoenixKitAI.speak(endpoint(), "hi")
      refute_received {:sent, _, _}
      assert Errors.message(:voice_required) =~ "voice"
    end

    test "a voice cannot reach another path" do
      stub(200, @audio)
      assert {:ok, _} = PhoenixKitAI.speak(endpoint(), "hi", voice: "../user?x=")
      assert_received {:sent, conn, _}
      assert conn.request_path == "/v1/text-to-speech/..%2Fuser%3Fx%3D"
    end

    test "a named provider string finds the same branch, address and default" do
      stub(200, @audio)

      ep = %{
        endpoint(%{provider_settings: %{"voice" => "stored"}})
        | provider: "elevenlabs:my-key",
          base_url: nil
      }

      assert {:ok, _} = PhoenixKitAI.speak(ep, "hi")
      assert_received {:sent, conn, _}
      assert conn.host == "api.elevenlabs.io"
      assert conn.request_path == "/v1/text-to-speech/stored"
    end
  end

  describe "timestamps" do
    @alignment %{
      "characters" => ["l", "e"],
      "character_start_times_seconds" => [0.0, 0.1],
      "character_end_times_seconds" => [0.1, 0.25]
    }

    test "come from the endpoint's own path, of the text as sent" do
      stub(200, %{
        "audio_base64" => Base.encode64(@audio),
        "alignment" => @alignment,
        "normalized_alignment" => %{@alignment | "characters" => ["x", "y"]}
      })

      assert {:ok, %{audio: @audio, format: "mp3", timestamps: timestamps}} =
               PhoenixKitAI.speak(endpoint(), "le", voice: "v1", with_timestamps: true)

      assert timestamps == [
               %{char: "l", start: 0.0, end: 0.1},
               %{char: "e", start: 0.1, end: 0.25}
             ]

      assert_received {:sent, conn, _}
      assert conn.request_path == "/v1/text-to-speech/v1/with-timestamps"
      assert conn.query_string == "output_format=mp3_44100_128"
    end

    test "are nil when the answer has none, the audio kept" do
      for alignment <- [nil, %{@alignment | "characters" => ["l"]}] do
        stub(200, %{"audio_base64" => Base.encode64(@audio), "alignment" => alignment})

        assert {:ok, %{audio: @audio, timestamps: nil}} =
                 PhoenixKitAI.speak(endpoint(), "le", voice: "v1", with_timestamps: true)
      end
    end

    test "an answer without audio is an error" do
      for body <- [%{"alignment" => nil}, %{"audio_base64" => "%%"}, %{"audio_base64" => ""}] do
        stub(200, body)

        assert {:error, :invalid_audio_response} =
                 PhoenixKitAI.speak(endpoint(), "le", voice: "v1", with_timestamps: true)
      end

      stub(200, "")
      assert {:error, :invalid_audio_response} = PhoenixKitAI.speak(endpoint(), "le", voice: "v1")
    end
  end

  describe "refusals" do
    defp speak_error(status, detail, opts \\ []) do
      stub(status, refusal(detail))

      {result, _log} =
        with_log(fn -> PhoenixKitAI.speak(endpoint(), "hi", [voice: "v1"] ++ opts) end)

      result
    end

    test "a spent quota is money, not a bad key, and is not tried again" do
      detail = %{"code" => "quota_exceeded", "message" => "You have 3 credits remaining"}
      retry = [retry: [max_attempts: 3, base_delay: 0]]

      assert {:error, :insufficient_credits} = speak_error(401, detail, retry)
      assert_received {:sent, _, _}
      refute_received {:sent, _, _}

      assert {:error, :insufficient_credits} =
               speak_error(401, %{"code" => "unauthorized", "status" => "quota_exceeded"})

      assert {:error, :insufficient_credits} =
               speak_error(402, %{"code" => "insufficient_credits"})
    end

    test "a missing permission is named" do
      detail = %{
        "status" => "missing_permissions",
        "code" => "unauthorized",
        "type" => "authentication_error",
        "message" =>
          "The API key you used is missing the permission text_to_speech to execute this operation."
      }

      assert {:error, {:missing_permission, "text_to_speech"} = reason} = speak_error(401, detail)
      assert Errors.message(reason) =~ "text_to_speech"

      assert {:error, {:missing_permission, nil} = reason} =
               speak_error(403, %{
                 "code" => "insufficient_permissions",
                 "message" => "You do not have the required permissions for this action."
               })

      assert Errors.message(reason) =~ "permission"
    end

    test "a wrong key, which the API answers with a 400" do
      assert {:error, :invalid_api_key} = speak_error(400, %{"code" => "invalid_api_key"})
      assert {:error, :invalid_api_key} = speak_error(401, %{"code" => "unauthorized"})
    end

    test "an unknown voice, an unknown model, too many at once" do
      assert {:error, :voice_not_found} = speak_error(404, %{"code" => "voice_not_found"})
      # This one has no `code` in the live answer.
      assert {:error, :model_not_found} = speak_error(400, %{"status" => "model_not_found"})
      assert {:error, :rate_limited} = speak_error(429, %{"code" => "concurrent_limit_exceeded"})
    end

    test "a 422 lists what is wrong; the row keeps it without the request's text" do
      ep = endpoint()

      stub(
        422,
        refusal([
          %{
            "loc" => ["body", "text"],
            "msg" => "Field required",
            "type" => "missing",
            "input" => "SECRET INPUT"
          }
        ])
      )

      capture_log(fn ->
        assert {:error, {:api_error, 422}} = PhoenixKitAI.speak(ep, "hi", voice: "v1")
      end)

      row = row(ep)
      refute inspect(row) =~ "SECRET INPUT"

      assert %{"message" => "body.text: Field required"} =
               ProviderError.parse(
                 JSON.encode!(refusal([%{"loc" => ["body", "text"], "msg" => "Field required"}]))
               )
    end

    test "a body of another shape is read by its status" do
      for detail <- ["Not Found", [], [1], %{}, nil] do
        assert ProviderError.parse(JSON.encode!(refusal(detail))) == nil
      end

      assert {:error, {:api_error, 500}} = speak_error(500, "oops")
    end

    test "the key and the text stay out of the log" do
      stub(401, refusal(%{"code" => "quota_exceeded", "message" => "no credits #{@key}"}))

      log =
        capture_log(fn -> PhoenixKitAI.speak(endpoint(), "SECRET TEXT", voice: "v1") end)

      assert log =~ "quota_exceeded"
      refute log =~ @key
      refute log =~ "SECRET TEXT"
    end
  end

  describe "cost, cache and limit" do
    test "the row is priced by the model and keeps the credits charged" do
      for {model, cost} <- [{"eleven_v4", "0.00064"}, {"eleven_flash_v2_5", "0.00032"}] do
        stub(200, @audio, [{"character-cost", "8"}])
        ep = endpoint(%{model: model})
        assert {:ok, %{cost: _}} = PhoenixKitAI.speak(ep, "le genou", voice: "v1")

        row = row(ep)
        assert Decimal.equal?(row.cost, Decimal.new(cost))
        assert row.metadata["credits"] == 8
        assert row.request_type == "tts"
      end
    end

    test "each model's rate; a model without one has no cost" do
      for {model, cost} <- [
            {"eleven_v4", "0.08"},
            {"eleven_v3", "0.08"},
            {"eleven_multilingual_v2", "0.08"},
            {"eleven_v4_turbo", "0.04"},
            {"eleven_flash_v2_5", "0.04"}
          ] do
        assert Decimal.equal?(TtsPricing.cost("elevenlabs:x", model, 1000, 0), Decimal.new(cost))
        assert TtsPricing.priced?("elevenlabs", model)
      end

      refute TtsPricing.priced?("elevenlabs", "eleven_v9")
      assert TtsPricing.cost("elevenlabs", 1000, 0) == nil
      # The others do not read the model.
      assert Decimal.equal?(TtsPricing.cost("xai", "any", 1000, 0), Decimal.new("0.015"))
    end

    test "settings, seed and speed are part of the cache key" do
      stub(200, @audio)
      ep = endpoint()
      base = [voice: "v1", cache: true]

      variants = [
        [],
        [seed: 1],
        [seed: 2],
        [speed: 0.9],
        [voice_settings: %{stability: 0.1}],
        [voice_settings: %{stability: 0.2}]
      ]

      for opts <- variants ++ variants, do: {:ok, _} = PhoenixKitAI.speak(ep, "hi", base ++ opts)

      for _ <- variants, do: assert_received({:sent, _, _})
      refute_received {:sent, _, _}
    end

    test "a limit can be set for the one endpoint" do
      ep = endpoint()
      previous = Application.fetch_env(:phoenix_kit_ai, :concurrency)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:phoenix_kit_ai, :concurrency, value)
          :error -> Application.delete_env(:phoenix_kit_ai, :concurrency)
        end
      end)

      Application.put_env(:phoenix_kit_ai, :concurrency, %{("endpoint:" <> ep.name) => 2})
      assert {_key, 2, _} = Limiter.limit_for(ep, [])
      assert Limiter.limit_for(endpoint(), []) == nil
    end
  end

  describe "a provider that only speaks" do
    test "is offered, with an address, and is not a chat provider" do
      assert "elevenlabs" in Endpoint.valid_providers()
      assert {"ElevenLabs", "elevenlabs"} in Endpoint.provider_options()
      refute "elevenlabs" in Endpoint.chat_providers()
      assert Endpoint.default_base_url("elevenlabs") == "https://api.elevenlabs.io/v1"
      assert endpoint().base_url == "https://api.elevenlabs.io/v1"

      assert Endpoint.speech_only?("elevenlabs:work")

      for other <- ["openai", "mistral", "xai", "nope", nil],
          do: refute(Endpoint.speech_only?(other))

      assert Endpoint.valid_providers() == Enum.uniq(Endpoint.valid_providers())
    end

    test "its endpoints are speech, whatever the model is called" do
      assert Endpoint.kind(endpoint()) == :tts
    end

    test "is not offered for translation or automation" do
      ep = endpoint()
      refute ep.uuid in Enum.map(PhoenixKitAI.Translations.list_endpoints(), &elem(&1, 0))
      refute ep.uuid in Enum.map(PhoenixKitAI.AutomationNodes.endpoint_options(), &elem(&1, 1))
      assert Lab.answering_endpoints([ep]) == []
    end

    test "anything but speech is refused without a request" do
      stub(200, @audio)
      ep = endpoint()

      assert {:error, :speech_only_provider} = PhoenixKitAI.ask(ep, "hi")
      assert {:error, :speech_only_provider} = PhoenixKitAI.embed(ep, "hi")
      refute_received {:sent, _, _}
      assert Errors.message(:speech_only_provider) =~ "speech"
    end
  end

  describe "the lists" do
    test "the models that speak" do
      stub(200, [
        %{
          "model_id" => "eleven_v4",
          "name" => "Eleven v4",
          "can_do_text_to_speech" => true,
          "maximum_text_length_per_request" => 100_000,
          "languages" => [%{"language_id" => "fr", "name" => "French"}]
        },
        %{"model_id" => "eleven_english_sts_v2", "can_do_text_to_speech" => false}
      ])

      assert {:ok, [%{id: "eleven_v4", name: "Eleven v4", architecture: architecture}]} =
               ElevenLabs.fetch_models(@key, nil)

      assert architecture == %{"max_characters" => 100_000, "languages" => ["fr"]}
      assert_received {:sent, conn, _}
      assert conn.request_path == "/v1/models"
      assert Plug.Conn.get_req_header(conn, "xi-api-key") == [@key]
    end

    test "a key without the permission says which" do
      stub(
        401,
        refusal(%{
          "status" => "missing_permissions",
          "message" => "The API key you used is missing the permission models_read to execute"
        })
      )

      capture_log(fn ->
        assert {:error, {:missing_permission, "models_read"}} = ElevenLabs.fetch_models(@key, nil)
      end)
    end

    test "every page of the voices, from v2, by language" do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        conn = Plug.Conn.fetch_query_params(conn)
        send(test_pid, {:page, conn.request_path, conn.query_params})
        second? = conn.query_params["next_page_token"] == "t2"

        body = %{
          "voices" => [
            %{
              "voice_id" => if(second?, do: "b", else: "a"),
              "name" => "Voice",
              "category" => "premade",
              "labels" => %{"language" => "fr"},
              "verified_languages" => [%{"language" => "it"}],
              "preview_url" =>
                if(second?, do: "javascript:alert(1)", else: "https://x.test/a.mp3")
            },
            %{"name" => "no id"}
          ],
          "has_more" => not second?,
          "next_page_token" => if(second?, do: nil, else: "t2")
        }

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, JSON.encode!(body))
      end)

      assert {:ok,
              [
                %{
                  voice_id: "a",
                  name: "Voice",
                  category: "premade",
                  labels: %{"language" => "fr"},
                  verified_languages: [%{"language" => "it"}],
                  preview_url: "https://x.test/a.mp3"
                },
                %{voice_id: "b", preview_url: nil}
              ]} = ElevenLabs.fetch_voices(@key, "https://api.elevenlabs.io/v1/", language: "fr")

      assert_received {:page, "/v2/voices", %{"page_size" => "100", "language" => "fr"}}
      assert_received {:page, "/v2/voices", %{"next_page_token" => "t2"}}
    end

    test "a list that repeats its page token ends" do
      stub(200, %{"voices" => [], "has_more" => true, "next_page_token" => "same"})
      assert {:ok, []} = ElevenLabs.fetch_voices(@key, nil)
    end
  end
end
