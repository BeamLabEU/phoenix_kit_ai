defmodule PhoenixKitAI.TTSTest do
  @moduledoc """
  Tests for the text-to-speech path: `Completion.text_to_speech/3` and the
  public `PhoenixKitAI.speak/3` entry point.

  The decoder is deliberately shape-tolerant — it accepts both the Mistral
  hosted base64-JSON shape (`{"audio_data": "<base64>"}`) and the raw binary
  audio body returned by OpenRouter / OSS vLLM — so both are exercised here.

  Uses `Req.Test` plug stubs to avoid external traffic. Production code is
  unaffected — the setup opts in via
  `Application.put_env(:phoenix_kit_ai, :req_options, plug: ...)`.
  """

  use PhoenixKitAI.DataCase, async: false

  import Ecto.Query

  alias PhoenixKitAI.{Completion, Request}
  alias PhoenixKitAI.Test.Repo, as: TestRepo

  @audio_bytes <<0xFF, 0xF3, 0x44, 0x00, 0x01, 0x02, 0x03>>

  setup do
    PhoenixKitAI.RequestCache.clear()
    on_exit(fn -> PhoenixKitAI.RequestCache.clear() end)

    Application.put_env(:phoenix_kit_ai, :req_options,
      plug: {Req.Test, PhoenixKitAI.TTSTest},
      retry: false
    )

    {:ok, _} =
      PhoenixKit.Settings.update_json_setting(
        "integration:openrouter:default",
        %{
          "api_key" => "sk-test-key",
          "status" => "connected",
          "provider" => "openrouter"
        }
      )

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_ai, :req_options)
    end)

    :ok
  end

  # Mistral hosted shape: JSON envelope carrying base64 audio.
  defp stub_base64_json(status, bytes) do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, JSON.encode!(%{"audio_data" => Base.encode64(bytes)}))
    end)
  end

  # OpenRouter / OSS vLLM shape: raw binary audio body.
  defp stub_raw(status, raw_body) do
    Req.Test.stub(__MODULE__, fn conn ->
      Plug.Conn.send_resp(conn, status, raw_body)
    end)
  end

  defp stub_json(status, body) do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, JSON.encode!(body))
    end)
  end

  @pcm :binary.copy(<<1, 2, 3, 4>>, 50)

  defp endpoint_fixture(attrs \\ %{}) do
    base = %{
      name: "TTS-EP-#{System.unique_integer([:positive])}",
      provider: "mistral",
      model: "voxtral-mini-tts-2603",
      api_key: "sk-test-key"
    }

    {:ok, ep} = PhoenixKitAI.create_endpoint(Map.merge(base, attrs))
    ep
  end

  describe "PhoenixKitAI.speak/3 — response shapes" do
    test "decodes the base64-JSON shape (Mistral hosted)" do
      stub_base64_json(200, @audio_bytes)
      ep = endpoint_fixture()

      assert {:ok, %{audio: @audio_bytes, format: "mp3"}} =
               PhoenixKitAI.speak(ep.uuid, "Bonjour", voice_id: "v-123")
    end

    test "decodes the raw-binary shape (OpenRouter / vLLM)" do
      stub_raw(200, @audio_bytes)
      ep = endpoint_fixture()

      assert {:ok, %{audio: @audio_bytes, format: "mp3"}} =
               PhoenixKitAI.speak(ep.uuid, "Bonjour", voice: "casual_male")
    end

    test "honours a non-default response_format" do
      stub_raw(200, @audio_bytes)
      ep = endpoint_fixture()

      assert {:ok, %{audio: @audio_bytes, format: "wav"}} =
               PhoenixKitAI.speak(ep.uuid, "Bonjour", response_format: "wav")
    end

    test "cache: true answers the second identical request from memory" do
      stub_raw(200, @audio_bytes)
      ep = endpoint_fixture()

      assert {:ok, %{audio: @audio_bytes}} = PhoenixKitAI.speak(ep.uuid, "Bonjour", cache: true)
      assert {:ok, %{audio: @audio_bytes}} = PhoenixKitAI.speak(ep.uuid, "Bonjour", cache: true)

      rows = TestRepo.all(from(r in Request, where: r.endpoint_uuid == ^ep.uuid))

      assert {[%{request_type: "tts"}],
              [%{request_type: "tts", cost: cached_cost, metadata: %{"cached" => true}}]} =
               Enum.split_with(rows, &(&1.metadata["cached"] != true))

      assert Decimal.equal?(cached_cost, 0)
    end

    test "returns :audio, :format and :timestamps (latency stays internal)" do
      stub_raw(200, @audio_bytes)
      ep = endpoint_fixture()

      assert {:ok, result} = PhoenixKitAI.speak(ep.uuid, "Bonjour")

      # `:timestamps` joined the public shape in 0.16.0 (xAI with_timestamps)
      # and is part of `speak/3`'s own @spec; it is nil for every other
      # provider, which is what this Mistral endpoint exercises. `latency_ms`
      # is still stripped before returning — it is logged, not exposed.
      assert Map.keys(result) |> Enum.sort() == [
               :audio,
               :cost,
               :format,
               :request_uuid,
               :timestamps
             ]

      assert is_nil(result.timestamps)
      assert %{request_type: "tts"} = PhoenixKitAI.get_request(result.request_uuid)
    end
  end

  describe "PhoenixKitAI.speak/3 — error mapping" do
    test "401 → :invalid_api_key" do
      stub_json(401, %{})
      ep = endpoint_fixture()
      assert {:error, :invalid_api_key} = PhoenixKitAI.speak(ep.uuid, "hi")
    end

    test "402 → :insufficient_credits" do
      stub_json(402, %{})
      ep = endpoint_fixture()
      assert {:error, :insufficient_credits} = PhoenixKitAI.speak(ep.uuid, "hi")
    end

    test "429 → :rate_limited" do
      stub_json(429, %{})
      ep = endpoint_fixture()
      assert {:error, :rate_limited} = PhoenixKitAI.speak(ep.uuid, "hi")
    end

    test "500 → {:api_error, 500}" do
      stub_json(500, %{})
      ep = endpoint_fixture()
      assert {:error, {:api_error, 500}} = PhoenixKitAI.speak(ep.uuid, "hi")
    end

    test "empty body → :invalid_audio_response" do
      stub_raw(200, "")
      ep = endpoint_fixture()
      assert {:error, :invalid_audio_response} = PhoenixKitAI.speak(ep.uuid, "hi")
    end

    test "JSON with un-decodable base64 → :invalid_audio_response" do
      stub_json(200, %{"audio_data" => "!!!not-base64!!!"})
      ep = endpoint_fixture()
      assert {:error, :invalid_audio_response} = PhoenixKitAI.speak(ep.uuid, "hi")
    end
  end

  describe "PhoenixKitAI.speak/3 — validation (no HTTP call)" do
    test "rejects an unknown endpoint" do
      assert {:error, :endpoint_not_found} =
               PhoenixKitAI.speak("019abc12-3456-7def-8901-234567890abc", "hi")
    end

    test "rejects a disabled endpoint" do
      ep = endpoint_fixture(%{enabled: false})
      assert {:error, :endpoint_disabled} = PhoenixKitAI.speak(ep.uuid, "hi")
    end
  end

  describe "PhoenixKitAI.speak/3 — request logging" do
    test "writes a tts success row with audio metadata and captured input" do
      stub_raw(200, @audio_bytes)
      ep = endpoint_fixture()

      assert {:ok, _} = PhoenixKitAI.speak(ep.uuid, "Bonjour, ça va ?", voice: "casual_male")

      row =
        PhoenixKitAI.list_requests()
        |> elem(0)
        |> Enum.find(&(&1.endpoint_uuid == ep.uuid))

      assert %{request_type: "tts", status: "success"} = row
      assert is_integer(row.latency_ms)
      # No token usage for TTS — billing is per-character, so the token
      # columns stay unset.
      assert row.input_tokens == 0
      assert row.output_tokens == 0

      # The cost is estimated from TtsPricing's rate table (no TTS provider
      # self-reports one). Mistral is $16 per 1M characters: 16 characters
      # are $0.000256, in dollars.
      assert String.length("Bonjour, ça va ?") == 16
      assert Decimal.equal?(row.cost, Decimal.new("0.000256"))

      assert row.metadata["input_chars"] == String.length("Bonjour, ça va ?")
      assert row.metadata["audio_format"] == "mp3"
      assert row.metadata["audio_bytes"] == byte_size(@audio_bytes)
      # Content capture defaults on.
      assert row.metadata["input"] == "Bonjour, ça va ?"
    end

    test "writes a tts error row on failure" do
      stub_json(429, %{})
      ep = endpoint_fixture()

      assert {:error, :rate_limited} = PhoenixKitAI.speak(ep.uuid, "Bonjour")

      row =
        PhoenixKitAI.list_requests()
        |> elem(0)
        |> Enum.find(&(&1.endpoint_uuid == ep.uuid))

      assert %{request_type: "tts", status: "error"} = row
      assert row.metadata["error_reason"] == ":rate_limited"
      assert row.error_message =~ "Rate limited"
    end

    test "redacts input text when capture_request_content is off" do
      Application.put_env(:phoenix_kit_ai, :capture_request_content, false)
      on_exit(fn -> Application.delete_env(:phoenix_kit_ai, :capture_request_content) end)

      stub_raw(200, @audio_bytes)
      ep = endpoint_fixture()

      assert {:ok, _} = PhoenixKitAI.speak(ep.uuid, "secret text")

      row =
        PhoenixKitAI.list_requests()
        |> elem(0)
        |> Enum.find(&(&1.endpoint_uuid == ep.uuid))

      assert row.metadata["content_redacted"] == true
      refute Map.has_key?(row.metadata, "input")
      # Aggregate (non-PII) metadata is still recorded.
      assert row.metadata["input_chars"] == String.length("secret text")
    end
  end

  describe "PhoenixKitAI.speak/3 — default voice from provider_settings" do
    test "Mistral endpoint sends the stored default as voice_id (documented field)" do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = JSON.decode!(raw)
        # Mistral documents `voice_id`; the stored slug goes there, not `voice`.
        assert body["voice_id"] == "stored_voice"
        refute Map.has_key?(body, "voice")

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, JSON.encode!(%{"audio_data" => Base.encode64(@audio_bytes)}))
      end)

      # endpoint_fixture defaults to provider "mistral".
      ep = endpoint_fixture(%{provider_settings: %{"voice" => "stored_voice"}})

      assert {:ok, %{audio: @audio_bytes}} = PhoenixKitAI.speak(ep.uuid, "Bonjour")
    end

    test "non-Mistral (OpenRouter) endpoint sends the stored default as voice" do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = JSON.decode!(raw)
        # OpenRouter speaks through chat: the voice is in `audio`, not voice_id.
        assert body["audio"]["voice"] == "casual_male"
        refute Map.has_key?(body, "voice_id")
        sse_audio(conn, @pcm)
      end)

      ep =
        endpoint_fixture(%{
          provider: "openrouter",
          model: "openai/gpt-audio-mini",
          provider_settings: %{"voice" => "casual_male"}
        })

      assert {:ok, %{format: "wav"}} = PhoenixKitAI.speak(ep.uuid, "Bonjour")
    end

    test "a speech stream that fails halfway is an error, not a clipped recording" do
      piece = %{"choices" => [%{"delta" => %{"audio" => %{"data" => Base.encode64(@pcm)}}}]}
      error = %{"error" => %{"code" => 502, "message" => "Provider disconnected"}}
      body = Enum.map_join([piece, error], "", &"data: #{JSON.encode!(&1)}\n\n")

      Req.Test.stub(__MODULE__, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_resp(200, body)
      end)

      ep = endpoint_fixture(%{provider: "openrouter", model: "openai/gpt-audio-mini"})

      assert {:error, {:api_error, 502}} = PhoenixKitAI.speak(ep.uuid, "Bonjour")
    end

    test "a stream error that is not a map still ends the call, audio before it included" do
      piece = %{"choices" => [%{"delta" => %{"audio" => %{"data" => Base.encode64(@pcm)}}}]}

      body =
        Enum.map_join(
          [piece, %{"error" => "Provider disconnected"}],
          "",
          &"data: #{JSON.encode!(&1)}\n\n"
        )

      Req.Test.stub(__MODULE__, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_resp(200, body)
      end)

      ep = endpoint_fixture(%{provider: "openrouter", model: "openai/gpt-audio-mini"})

      assert {:error, {:api_error, 502}} = PhoenixKitAI.speak(ep.uuid, "Bonjour")
    end

    test "a whole-body error that is not a map is classified, not :invalid_audio_response" do
      Req.Test.stub(__MODULE__, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, JSON.encode!(%{"error" => "Overloaded"}))
      end)

      ep = endpoint_fixture(%{provider: "openrouter", model: "openai/gpt-audio-mini"})

      assert {:error, {:api_error, 502}} = PhoenixKitAI.speak(ep.uuid, "Bonjour")
    end

    test "an explicit caller voice overrides the stored default" do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = JSON.decode!(raw)
        assert body["voice"] == "caller_voice"

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, JSON.encode!(%{"audio_data" => Base.encode64(@audio_bytes)}))
      end)

      ep = endpoint_fixture(%{provider_settings: %{"voice" => "stored_voice"}})

      assert {:ok, _} = PhoenixKitAI.speak(ep.uuid, "Bonjour", voice: "caller_voice")
    end
  end

  describe "Completion.text_to_speech/3 — request body" do
    test "sends model, input, response_format and only the present voice field" do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = JSON.decode!(raw)

        assert body == %{
                 "model" => "voxtral-mini-tts-2603",
                 "input" => "Bonjour",
                 "response_format" => "mp3",
                 "voice" => "casual_male"
               }

        refute Map.has_key?(body, "voice_id")

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, JSON.encode!(%{"audio_data" => Base.encode64(@audio_bytes)}))
      end)

      ep = endpoint_fixture()

      assert {:ok, %{audio: @audio_bytes}} =
               Completion.text_to_speech(ep, "Bonjour", voice: "casual_male")
    end

    test "sends instructions for a gpt-4o-mini-tts endpoint (steerable OpenAI family)" do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = JSON.decode!(raw)

        assert body["instructions"] == "Read this as Italian; keep a warm, upbeat tone."

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, JSON.encode!(%{"audio_data" => Base.encode64(@audio_bytes)}))
      end)

      ep = endpoint_fixture(%{provider: "openai", model: "gpt-4o-mini-tts"})

      assert {:ok, %{audio: @audio_bytes}} =
               Completion.text_to_speech(ep, "Come stai?",
                 instructions: "Read this as Italian; keep a warm, upbeat tone."
               )
    end

    test "sends instructions for a dated gpt-4o-mini-tts snapshot" do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = JSON.decode!(raw)

        assert body["instructions"] == "Read this as Italian; keep a warm, upbeat tone."

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, JSON.encode!(%{"audio_data" => Base.encode64(@audio_bytes)}))
      end)

      # OpenAI publishes dated snapshots of this family (e.g. pinned in an
      # endpoint's model field as "gpt-4o-mini-tts-2025-12-15") — the trailing
      # date must not defeat the steerable-family match.
      ep = endpoint_fixture(%{provider: "openai", model: "gpt-4o-mini-tts-2025-12-15"})

      assert {:ok, %{audio: @audio_bytes}} =
               Completion.text_to_speech(ep, "Come stai?",
                 instructions: "Read this as Italian; keep a warm, upbeat tone."
               )
    end

    test "omits instructions when the caller doesn't pass it" do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = JSON.decode!(raw)

        refute Map.has_key?(body, "instructions")

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, JSON.encode!(%{"audio_data" => Base.encode64(@audio_bytes)}))
      end)

      ep = endpoint_fixture()

      assert {:ok, %{audio: @audio_bytes}} = Completion.text_to_speech(ep, "Bonjour")
    end

    test "drops instructions for a Mistral voxtral endpoint instead of sending them (422 otherwise)" do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = JSON.decode!(raw)

        refute Map.has_key?(body, "instructions")

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, JSON.encode!(%{"audio_data" => Base.encode64(@audio_bytes)}))
      end)

      # Mistral's voxtral-*-tts hard-fails the whole request with HTTP 422
      # on an unrecognized `instructions` field — dropping it is the only
      # safe option, not just a nicety.
      ep = endpoint_fixture(%{provider: "mistral", model: "voxtral-mini-tts-2603"})

      assert {:ok, %{audio: @audio_bytes}} =
               Completion.text_to_speech(ep, "Bonjour",
                 instructions: "Read this as French; keep it neutral."
               )
    end

    test "drops instructions for OpenAI's older tts-1 (predates steering support)" do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = JSON.decode!(raw)

        refute Map.has_key?(body, "instructions")

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, JSON.encode!(%{"audio_data" => Base.encode64(@audio_bytes)}))
      end)

      ep = endpoint_fixture(%{provider: "openai", model: "tts-1"})

      assert {:ok, %{audio: @audio_bytes}} =
               Completion.text_to_speech(ep, "Hello", instructions: "Speak warmly.")
    end
  end

  describe "Completion.text_to_speech/3 — xAI (POST /v1/tts, batch REST)" do
    # xAI's documented shape: {"audio": <base64>, "content_type", "duration"}
    # — not the Mistral audio_data envelope. Kept as one of two response
    # shapes the decoder tolerates; see the "raw binary body" test below for
    # the live API's actual shape.
    defp stub_xai_audio(status, bytes, extra \\ %{}) do
      Req.Test.stub(__MODULE__, fn conn ->
        body =
          Map.merge(
            %{"audio" => Base.encode64(bytes), "content_type" => "audio/mpeg", "duration" => 1.2},
            extra
          )

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(status, JSON.encode!(body))
      end)
    end

    defp xai_endpoint_fixture(attrs \\ %{}) do
      endpoint_fixture(Map.merge(%{provider: "xai", model: "grok-4.5"}, attrs))
    end

    test "sends text/language/voice_id/output_format and decodes the response" do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = JSON.decode!(raw)

        assert body == %{
                 "text" => "Bonjour",
                 "language" => "fr",
                 "voice_id" => "eve",
                 "output_format" => %{"codec" => "mp3"}
               }

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, JSON.encode!(%{"audio" => Base.encode64(@audio_bytes)}))
      end)

      ep = xai_endpoint_fixture()

      assert {:ok, %{audio: @audio_bytes, format: "mp3"}} =
               Completion.text_to_speech(ep, "Bonjour", language: "fr", voice_id: "eve")
    end

    test "defaults language to auto when not provided" do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        assert JSON.decode!(raw)["language"] == "auto"

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, JSON.encode!(%{"audio" => Base.encode64(@audio_bytes)}))
      end)

      ep = xai_endpoint_fixture()
      assert {:ok, _} = Completion.text_to_speech(ep, "Bonjour")
    end

    test "accepts :voice as a voice_id alias" do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        assert JSON.decode!(raw)["voice_id"] == "leo"

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, JSON.encode!(%{"audio" => Base.encode64(@audio_bytes)}))
      end)

      ep = xai_endpoint_fixture()
      assert {:ok, _} = Completion.text_to_speech(ep, "Bonjour", voice: "leo")
    end

    test "passes sample_rate/bit_rate/speed through when present" do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = JSON.decode!(raw)

        assert body["output_format"] == %{
                 "codec" => "wav",
                 "sample_rate" => 24_000,
                 "bit_rate" => 64_000
               }

        assert body["speed"] == 1.2

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, JSON.encode!(%{"audio" => Base.encode64(@audio_bytes)}))
      end)

      ep = xai_endpoint_fixture()

      assert {:ok, _} =
               Completion.text_to_speech(ep, "Bonjour",
                 response_format: "wav",
                 sample_rate: 24_000,
                 bit_rate: 64_000,
                 speed: 1.2
               )
    end

    test "returns latency + format alongside decoded audio" do
      stub_xai_audio(200, @audio_bytes)
      ep = xai_endpoint_fixture()

      assert {:ok, %{audio: @audio_bytes, format: "mp3", latency_ms: latency}} =
               Completion.text_to_speech(ep, "Bonjour")

      assert is_integer(latency)
    end

    test "missing audio field returns :invalid_audio_response" do
      stub_xai_audio(200, @audio_bytes, %{"audio" => nil})
      ep = xai_endpoint_fixture()
      assert {:error, :invalid_audio_response} = Completion.text_to_speech(ep, "Bonjour")
    end

    test "un-decodable base64 returns :invalid_audio_response" do
      Req.Test.stub(__MODULE__, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, JSON.encode!(%{"audio" => "!!!not-base64!!!"}))
      end)

      ep = xai_endpoint_fixture()
      assert {:error, :invalid_audio_response} = Completion.text_to_speech(ep, "Bonjour")
    end

    test "decodes a raw binary body (the live API's actual response shape)" do
      stub_raw(200, @audio_bytes)
      ep = xai_endpoint_fixture()

      assert {:ok, %{audio: @audio_bytes, format: "mp3"}} =
               Completion.text_to_speech(ep, "Bonjour")
    end

    test "401 maps to :invalid_api_key same as the generic path" do
      stub_json(401, %{})
      ep = xai_endpoint_fixture()
      assert {:error, :invalid_api_key} = Completion.text_to_speech(ep, "Bonjour")
    end

    test "callable end-to-end via PhoenixKitAI.speak/3, not just Completion directly" do
      stub_xai_audio(200, @audio_bytes)
      ep = xai_endpoint_fixture()

      assert {:ok, %{audio: @audio_bytes, format: "mp3"}} =
               PhoenixKitAI.speak(ep.uuid, "Bonjour", voice_id: "eve", language: "fr")
    end

    test "a named integration connection (xai:my-key) still dispatches to the xAI branch" do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        assert JSON.decode!(raw)["text"] == "Bonjour"

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, JSON.encode!(%{"audio" => Base.encode64(@audio_bytes)}))
      end)

      ep = xai_endpoint_fixture(%{provider: "xai:personal"})
      assert {:ok, %{audio: @audio_bytes}} = Completion.text_to_speech(ep, "Bonjour")
    end

    test "with_timestamps: true is sent through" do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        assert JSON.decode!(raw)["with_timestamps"] == true

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, JSON.encode!(%{"audio" => Base.encode64(@audio_bytes)}))
      end)

      ep = xai_endpoint_fixture()
      assert {:ok, _} = Completion.text_to_speech(ep, "Bonjour", with_timestamps: true)
    end

    test "with_timestamps omitted sends no such field" do
      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        refute Map.has_key?(JSON.decode!(raw), "with_timestamps")

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, JSON.encode!(%{"audio" => Base.encode64(@audio_bytes)}))
      end)

      ep = xai_endpoint_fixture()
      assert {:ok, _} = Completion.text_to_speech(ep, "Bonjour")
    end

    test "parses audio_timestamps into a flat char/start/end list" do
      stub_xai_audio(200, @audio_bytes, %{
        "audio_timestamps" => %{
          "graph_chars" => ["H", "i"],
          "graph_times" => [[0.0, 0.05], [0.05, 0.12]]
        }
      })

      ep = xai_endpoint_fixture()

      assert {:ok, %{timestamps: timestamps}} =
               Completion.text_to_speech(ep, "Hi", with_timestamps: true)

      assert timestamps == [
               %{char: "H", start: 0.0, end: 0.05},
               %{char: "i", start: 0.05, end: 0.12}
             ]
    end

    test "no audio_timestamps in the response means timestamps: nil" do
      stub_xai_audio(200, @audio_bytes)
      ep = xai_endpoint_fixture()

      assert {:ok, %{timestamps: nil}} = Completion.text_to_speech(ep, "Bonjour")
    end

    test "malformed audio_timestamps (mismatched array lengths) degrades to nil, not a crash" do
      stub_xai_audio(200, @audio_bytes, %{
        "audio_timestamps" => %{
          "graph_chars" => ["H", "i"],
          "graph_times" => [[0.0, 0.05]]
        }
      })

      ep = xai_endpoint_fixture()
      assert {:ok, %{timestamps: nil}} = Completion.text_to_speech(ep, "Hi")
    end

    test "callable end-to-end via PhoenixKitAI.speak/3, timestamps included" do
      stub_xai_audio(200, @audio_bytes, %{
        "audio_timestamps" => %{
          "graph_chars" => ["H", "i"],
          "graph_times" => [[0.0, 0.05], [0.05, 0.12]]
        }
      })

      ep = xai_endpoint_fixture()

      assert {:ok, %{audio: @audio_bytes, timestamps: [%{char: "H"}, %{char: "i"}]}} =
               PhoenixKitAI.speak(ep.uuid, "Hi", voice_id: "eve", with_timestamps: true)
    end
  end

  describe "Completion.text_to_speech/3 — non-xAI providers always return timestamps: nil" do
    test "Mistral/OpenAI-compatible path has no with_timestamps concept" do
      stub_base64_json(200, @audio_bytes)
      ep = endpoint_fixture(%{provider: "mistral", model: "voxtral-mini-tts-latest"})

      assert {:ok, %{timestamps: nil}} =
               Completion.text_to_speech(ep, "Bonjour", with_timestamps: true, voice_id: "v-123")
    end
  end

  describe "PhoenixKitAI.speak/3 — OpenRouter (streamed chat with audio)" do
    test "asks a speaking model to read the text; the PCM comes back as WAV, with the cost" do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:post, conn.request_path, JSON.decode!(raw)})
        sse_audio(conn, @pcm, 0.000115)
      end)

      ep = endpoint_fixture(%{provider: "openrouter", model: "openai/gpt-audio-mini"})

      assert {:ok, result} =
               PhoenixKitAI.speak(ep.uuid, "Tere tulemast",
                 voice: "coral",
                 instructions: "Slowly"
               )

      assert_received {:post, "/api/v1/chat/completions", body}
      assert body["stream"] == true
      assert body["modalities"] == ["text", "audio"]
      assert body["audio"] == %{"voice" => "coral", "format" => "pcm16"}

      assert [
               %{"role" => "system", "content" => system},
               %{"role" => "user", "content" => "Tere tulemast"}
             ] =
               body["messages"]

      assert system =~ "exactly as written"
      assert system =~ "Slowly"

      assert result.format == "wav"
      assert <<"RIFF", _::little-32, "WAVE", _::binary>> = result.audio
      assert binary_part(result.audio, 44, byte_size(@pcm)) == @pcm
      assert result.transcript == "Hello there"
      assert Decimal.equal?(result.cost, Decimal.new("0.000115"))

      row = PhoenixKitAI.get_request(result.request_uuid)
      assert %{request_type: "tts", input_tokens: 15, output_tokens: 39} = row
      assert Decimal.equal?(row.cost, Decimal.new("0.000115"))
    end

    test "an error in the stream is the call's error; no audio is :invalid_audio_response" do
      Req.Test.stub(__MODULE__, fn conn ->
        body =
          "data: " <>
            JSON.encode!(%{"error" => %{"code" => 400, "message" => "Audio not supported"}}) <>
            "\n\n"

        Plug.Conn.send_resp(conn, 200, body)
      end)

      ep = endpoint_fixture(%{provider: "openrouter", model: "openai/gpt-6-luna"})
      assert {:error, _} = PhoenixKitAI.speak(ep.uuid, "Hi")

      Req.Test.stub(__MODULE__, fn conn -> Plug.Conn.send_resp(conn, 200, "data: [DONE]\n\n") end)
      assert {:error, :invalid_audio_response} = PhoenixKitAI.speak(ep.uuid, "Hi again")
    end
  end

  # OpenRouter's speaking models answer as a streamed chat: audio pieces
  # (base64 PCM), what was said, and the usage with its cost.
  defp sse_audio(conn, pcm, cost \\ 0.0001) do
    half = div(byte_size(pcm), 2)
    <<a::binary-size(half), b::binary>> = pcm

    events = [
      %{"choices" => [%{"delta" => %{"audio" => %{"id" => "a1", "transcript" => "Hello "}}}]},
      %{"choices" => [%{"delta" => %{"audio" => %{"data" => Base.encode64(a)}}}]},
      %{
        "choices" => [
          %{"delta" => %{"audio" => %{"data" => Base.encode64(b), "transcript" => "there"}}}
        ]
      },
      %{
        "choices" => [],
        "usage" => %{"prompt_tokens" => 15, "completion_tokens" => 39, "cost" => cost}
      }
    ]

    body =
      Enum.map_join(events, "", &("data: " <> JSON.encode!(&1) <> "\n\n")) <> "data: [DONE]\n\n"

    conn
    |> Plug.Conn.put_resp_content_type("text/event-stream")
    |> Plug.Conn.send_resp(200, body)
  end
end
