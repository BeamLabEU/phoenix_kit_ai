defmodule PhoenixKitAI.SweepReviewFixesTest do
  @moduledoc "What the review of PR #74 found in it."

  use PhoenixKitAI.DataCase, async: false

  @moduletag :capture_log

  alias PhoenixKitAI.{CallCost, Prompt, TranslateWorker, Video}

  defmodule ExitingAdapter do
    def fetch(_type, _uuid), do: exit(:timeout)
    def source_fields(_resource, _lang), do: %{}
    def put_translation(_resource, _lang, _fields, _opts), do: {:error, :unused}
  end

  test "a value with a text form goes into a prompt as that text, not as quoted JSON" do
    for {value, text} <- [
          {Decimal.new("12.50"), "12.50"},
          {~D[2026-12-29], "2026-12-29"},
          {~U[2026-12-29 10:00:00Z], "2026-12-29 10:00:00Z"},
          {%{"a" => 1}, ~s({"a":1})}
        ] do
      assert {:ok, rendered} = Prompt.render(%Prompt{content: "For {{v}}."}, %{"v" => value})
      assert rendered == "For #{text}."
    end
  end

  test "a manual price covers the dated snapshot its model answers as" do
    endpoint = %{
      provider: "anthropic",
      base_url: "https://api.anthropic.com/v1",
      model: "claude-opus-4-5",
      provider_settings: %{
        "pricing" => %{"model" => "claude-opus-4-5", "input" => "1.00", "output" => "1.00"}
      }
    }

    assert {cost, %{cost_source: "manual"}} =
             CallCost.for_call(endpoint, "claude-opus-4-5-20251101", nil, 1_000_000, 0)

    assert Decimal.equal?(cost, 1)

    # Another model is still the table's to price.
    assert {_cost, %{cost_source: "table"}} =
             CallCost.for_call(endpoint, "claude-haiku-4-5", nil, 1_000_000, 0)
  end

  describe "translate_query/3" do
    setup do
      test = self()
      PhoenixKitAI.enable_system()

      Application.put_env(:phoenix_kit_ai, :req_options, plug: {Req.Test, __MODULE__})
      on_exit(fn -> Application.delete_env(:phoenix_kit_ai, :req_options) end)

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test, {:body, JSON.decode!(raw)})

        Req.Test.json(conn, %{
          "choices" => [%{"message" => %{"role" => "assistant", "content" => "sleeping cat"}}]
        })
      end)
    end

    defp translate_with(provider, base_url) do
      {:ok, ep} =
        PhoenixKitAI.create_endpoint(%{
          name: "Query #{System.unique_integer([:positive])}",
          provider: provider,
          base_url: base_url,
          model: "some-model",
          api_key: "sk-test"
        })

      assert PhoenixKitAI.translate_query(ep.uuid, "спящая кошка", cache: false) == "sleeping cat"
      assert_received {:body, body}
      body
    end

    test "sends no `reasoning` to a provider that has no such switch" do
      refute Map.has_key?(translate_with("openai", "https://api.openai.com/v1"), "reasoning")
      refute Map.has_key?(translate_with("mistral", "https://api.mistral.ai/v1"), "reasoning")
    end

    test "still turns thinking off where it can" do
      assert translate_with("openrouter", "https://openrouter.ai/api/v1")["reasoning"] ==
               %{"enabled" => false}

      assert translate_with("deepseek", "https://api.deepseek.com/v1")["thinking"] ==
               %{"type" => "disabled"}
    end
  end

  describe "a translation job" do
    test "whose adapter exits on the last attempt ends in a discard, not a crash" do
      Application.put_env(:phoenix_kit_ai, :translatables, [{"exiting_thing", ExitingAdapter}])
      on_exit(fn -> Application.delete_env(:phoenix_kit_ai, :translatables) end)

      args = %{
        "resource_type" => "exiting_thing",
        "resource_uuid" => Ecto.UUID.generate(),
        "endpoint_uuid" => Ecto.UUID.generate(),
        "prompt_uuid" => Ecto.UUID.generate(),
        "source_lang" => "en",
        "target_lang" => "es"
      }

      assert {:discard, {:adapter_error, {:exception, "exit: " <> _}}} =
               TranslateWorker.perform(%Oban.Job{args: args, attempt: 3, max_attempts: 3})

      assert catch_exit(
               TranslateWorker.perform(%Oban.Job{args: args, attempt: 1, max_attempts: 3})
             ) == :timeout
    end

    test "retries every status the client retries, and names a cut-off answer" do
      for status <- [520, 521, 522, 523, 524, 529],
          do: assert(TranslateWorker.retryable?({:ai_error, {:api_error, status}}))

      assert TranslateWorker.classify_reason({:ai_error, {:output_truncated, nil}}) ==
               {"ai_error", "output_truncated"}
    end
  end

  # ffmpeg and ffprobe stood in for by shell scripts, so no real one is needed.
  describe "Video.split/2" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      path = System.get_env("PATH")
      System.put_env("PATH", dir)
      on_exit(fn -> System.put_env("PATH", path) end)
    end

    defp tool(dir, name, script) do
      path = Path.join(dir, name)
      File.write!(path, "#!/bin/sh\n" <> script)
      File.chmod!(path, 0o755)
      path
    end

    @probe ~S"""
    echo '{"format":{"format_name":"mov,mp4","duration":"8"},"streams":[{"codec_type":"video"}]}'
    """

    test "one slow frame may use the time the others do not", %{tmp_dir: dir} do
      tool(dir, "ffprobe", @probe)

      # The first frame takes a second; an equal share of 4 s for 8 frames is
      # 0.4 s.
      tool(dir, "ffmpeg", """
      if [ ! -e #{dir}/seen ]; then : > #{dir}/seen; /bin/sleep 1; fi
      printf jpeg
      """)

      assert {:ok, %{frames: frames}} = Video.split("video", frames: 8, total_timeout: 4_000)
      assert length(frames) == 8
    end

    test "the frames together stay within the total", %{tmp_dir: dir} do
      tool(dir, "ffprobe", @probe)
      tool(dir, "ffmpeg", "/bin/sleep 0.3; printf jpeg\n")

      assert {:error, :timeout} = Video.split("video", frames: 8, total_timeout: 700)
    end

    test "an ffmpeg that is gone when it is needed is said so", %{tmp_dir: dir} do
      ffmpeg = tool(dir, "ffmpeg", "printf jpeg\n")
      tool(dir, "ffprobe", "/bin/rm -f #{ffmpeg}\n" <> @probe)

      assert {:error, :ffmpeg_missing} = Video.split("video", frames: 2)
    end
  end
end
