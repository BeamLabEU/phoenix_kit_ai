defmodule PhoenixKitAI.Web.EndpointFormElevenLabsTest do
  @moduledoc """
  The endpoint form on ElevenLabs: the one model type, the voice picker with
  its language filter and sample, and what is left when the key may not read
  the models or the voices.
  """

  use PhoenixKitAI.LiveCase

  import ExUnit.CaptureLog
  import PhoenixKitAI.Web.EndpointForm, only: [elevenlabs_voice_picker: 1]

  @models [
    %{
      "model_id" => "eleven_v4",
      "name" => "Eleven v4",
      "can_do_text_to_speech" => true,
      "maximum_text_length_per_request" => 100_000
    }
  ]

  @voices [
    %{
      "voice_id" => "sarah",
      "name" => "Sarah",
      "labels" => %{"language" => "en", "accent" => "american", "gender" => "female"},
      "verified_languages" => [%{"language" => "fr"}],
      "preview_url" => "https://samples.test/sarah.mp3"
    },
    %{
      "voice_id" => "bill",
      "name" => "Bill",
      "labels" => %{"language" => "en", "accent" => "british", "gender" => "male"},
      "preview_url" => "https://samples.test/bill.mp3"
    }
  ]

  setup do
    on_exit(fn -> Application.delete_env(:phoenix_kit_ai, :req_options) end)
    :ok
  end

  # `:denied` for a list the key may not read.
  defp stub(models, voices) do
    name = Module.concat(__MODULE__, "Stub#{System.unique_integer([:positive])}")

    Req.Test.stub(name, fn conn ->
      {answer, permission} =
        case conn.request_path do
          "/v1/models" -> {models, "models_read"}
          "/v2/voices" -> {voices, "voices_read"}
        end

      {status, body} =
        if answer == :denied,
          do:
            {401,
             %{
               "detail" => %{
                 "status" => "missing_permissions",
                 "message" => "The API key you used is missing the permission #{permission} to"
               }
             }},
          else: {200, answer}

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, JSON.encode!(body))
    end)

    Application.put_env(:phoenix_kit_ai, :req_options, plug: {Req.Test, name}, retry: false)
    name
  end

  # The endpoint's edit form with its connection's key in place and the
  # validation passed, as after core's Test Connection.
  defp edit_form(conn, stub, attrs \\ []) do
    {:ok, %{uuid: uuid}} =
      PhoenixKit.Integrations.add_connection(
        "elevenlabs",
        "el-#{System.unique_integer([:positive])}"
      )

    endpoint =
      fixture_endpoint(
        [name: "EL", provider: "elevenlabs", model: "eleven_v4", integration_uuid: uuid] ++ attrs
      )

    {:ok, view, _html} = live(conn, "/en/admin/ai/endpoints/#{endpoint.uuid}/edit")
    Req.Test.allow(stub, self(), view.pid)

    {:ok, _} = PhoenixKit.Integrations.save_setup(uuid, %{"api_key" => "sk_test"})
    send(view.pid, {:validation_done, uuid, :ok})
    render_async(view, 2_000)
    {view, endpoint}
  end

  test "text to speech is its one model type, though the model is not called tts", %{conn: conn} do
    {view, _} = edit_form(conn, stub(@models, %{"voices" => @voices, "has_more" => false}))

    assert has_element?(view, "#endpoint-model-type option[value=tts]")
    refute has_element?(view, "#endpoint-model-type option[value=text]")
    refute has_element?(view, "#endpoint-manual-price")
    refute has_element?(view, "#endpoint-declared-capabilities")

    html = render(view)
    assert html =~ "Eleven v4"
    assert html =~ "characters"
  end

  test "voices with accent and gender, narrowed by language, the picked one kept", %{conn: conn} do
    {view, _} =
      edit_form(conn, stub(@models, %{"voices" => @voices, "has_more" => false}),
        provider_settings: %{"voice" => "bill"}
      )

    assert has_element?(view, "#endpoint-voice option[value=sarah]", "american, female")
    assert has_element?(view, "#endpoint-voice option[value=bill][selected]", "british, male")
    assert has_element?(view, "audio[src='https://samples.test/bill.mp3']")

    render_hook(view, "filter_voices", %{"voice_language" => "fr"})
    assert has_element?(view, "#endpoint-voice option[value=sarah]")
    # Not French, but it is the stored choice: a save must not drop it.
    assert has_element?(view, "#endpoint-voice option[value=bill][selected]")
  end

  test "without models_read a model id is typed, and the voices are still there", %{conn: conn} do
    capture_log(fn ->
      {view, _} = edit_form(conn, stub(:denied, %{"voices" => @voices, "has_more" => false}))
      assert render(view) =~ "models_read"
      assert has_element?(view, "#manual_model_input:not([disabled])")
      assert has_element?(view, "#endpoint-voice option[value=sarah]")

      render_hook(view, "set_manual_model", %{"model" => "eleven_v5"})
      assert render(view) =~ "eleven_v5"
    end)
  end

  test "without voices_read the voice is a text field", %{conn: conn} do
    capture_log(fn ->
      {view, _} =
        edit_form(conn, stub(@models, :denied), provider_settings: %{"voice" => "typed-voice"})

      refute has_element?(view, "#endpoint-voice")

      assert has_element?(
               view,
               "input[type=text][name='endpoint[provider_settings][voice]'][value=typed-voice]"
             )
    end)
  end

  test "switching the provider to ElevenLabs sets the one model type", %{conn: conn} do
    stub = stub(@models, %{"voices" => @voices, "has_more" => false})

    {:ok, %{uuid: uuid}} = PhoenixKit.Integrations.add_connection("elevenlabs", "el-switch")
    {:ok, view, _html} = live(conn, "/en/admin/ai/endpoints/new")
    Req.Test.allow(stub, self(), view.pid)
    {:ok, _} = PhoenixKit.Integrations.save_setup(uuid, %{"api_key" => "sk_test"})

    render_change(view, "validate", %{"endpoint" => %{"provider" => "elevenlabs"}})
    render_hook(view, "select_provider_connection", %{"uuid" => uuid, "action" => "select"})
    send(view.pid, {:validation_done, uuid, :ok})
    render(view)
    render_async(view, 2_000)

    assert has_element?(view, "#endpoint-model-type option[value=tts]")
    refute has_element?(view, "#endpoint-model-type option[value=text]")
    assert has_element?(view, "#endpoint-voice option[value=sarah]")
  end

  test "a stored voice the account no longer lists stays selected" do
    html =
      render_component(&elevenlabs_voice_picker/1, voices: [], value: "gone", language: "")

    assert html =~ ~r/<option[^>]*selected[^>]*value="gone"|<option[^>]*value="gone"[^>]*selected/
  end
end
