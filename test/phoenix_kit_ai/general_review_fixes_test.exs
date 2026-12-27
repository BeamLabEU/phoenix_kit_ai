defmodule PhoenixKitAI.GeneralReviewFixesTest do
  @moduledoc """
  Fixes from a general review of the module: a prompt's use is counted in the
  database, "last used" lists put the unused rows last, temporary files are
  written exclusively and a failed write is an error, a usage row queued for a
  writer that is gone is written at once, a reservation handed to the writer
  outlives its caller, a download that cannot succeed is not retried, and a
  translation whose adapter raises still ends with a failure event.
  """

  use PhoenixKitAI.DataCase, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias PhoenixKitAI.{AutomationNodes, Prompt, Request, RequestLog, Reservations, TempFile}
  alias PhoenixKitAI.Test.Repo, as: TestRepo
  alias PhoenixKitAI.TranslateWorker

  defp endpoint(attrs \\ %{}) do
    {:ok, ep} =
      PhoenixKitAI.create_endpoint(
        Map.merge(
          %{
            name: "GR-EP-#{System.unique_integer([:positive])}",
            provider: "openrouter",
            model: "a/b",
            api_key: "sk-test-key"
          },
          attrs
        )
      )

    ep
  end

  defp prompt(attrs \\ %{}) do
    {:ok, p} =
      PhoenixKitAI.create_prompt(
        Map.merge(%{name: "GR-P-#{System.unique_integer([:positive])}", content: "Hi"}, attrs)
      )

    p
  end

  describe "record_prompt_usage/1" do
    test "counts in the database, so a stale struct loses nothing" do
      p = prompt()

      # The same struct twice: written from the struct, both would store 1.
      assert {:ok, %Prompt{usage_count: 1}} = PhoenixKitAI.record_prompt_usage(p)
      assert {:ok, %Prompt{usage_count: 2} = stored} = PhoenixKitAI.record_prompt_usage(p)
      assert %DateTime{} = stored.last_used_at
      assert TestRepo.get!(Prompt, p.uuid).usage_count == 2
    end

    test "a prompt deleted meanwhile is an error, not a raise" do
      p = prompt()
      {:ok, _} = PhoenixKitAI.delete_prompt(p)

      assert {:error, {:prompt_error, :not_found}} = PhoenixKitAI.record_prompt_usage(p)
    end
  end

  describe "sorting by last use" do
    test "endpoints never used come last, newest use first" do
      unused = endpoint()
      used = endpoint()

      {:ok, _} =
        PhoenixKitAI.create_request(%{endpoint_uuid: used.uuid, model: "a/b", status: "success"})

      {rows, _total} = PhoenixKitAI.list_endpoints(sort_by: :last_used, sort_dir: :desc)
      uuids = Enum.map(rows, & &1.uuid)

      assert Enum.find_index(uuids, &(&1 == used.uuid)) <
               Enum.find_index(uuids, &(&1 == unused.uuid))
    end

    test "prompts never used come last, newest use first" do
      unused = prompt()
      used = prompt()
      {:ok, _} = PhoenixKitAI.record_prompt_usage(used)

      uuids =
        [sort_by: :last_used_at, sort_dir: :desc]
        |> PhoenixKitAI.list_prompts()
        |> Enum.map(& &1.uuid)

      assert Enum.find_index(uuids, &(&1 == used.uuid)) <
               Enum.find_index(uuids, &(&1 == unused.uuid))
    end
  end

  describe "TempFile" do
    test "writes a new file readable by its owner only, under a random name" do
      path = TempFile.path("pk_ai_test_", ".bin")
      on_exit(fn -> File.rm(path) end)

      refute path == TempFile.path("pk_ai_test_", ".bin")
      assert String.ends_with?(path, ".bin")
      assert :ok = TempFile.write(path, "bytes")
      assert File.read!(path) == "bytes"
      assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    end

    test "refuses a path that exists and leaves the file alone" do
      path = TempFile.path("pk_ai_test_")
      on_exit(fn -> File.rm(path) end)
      File.write!(path, "another call's")

      assert {:error, {:storage_write, :eexist}} = TempFile.write(path, "mine")
      assert File.read!(path) == "another call's"
    end

    test "a file that cannot be created is a storage error" do
      path = Path.join([System.tmp_dir!(), "pk_ai_no_such_dir_#{System.unique_integer()}", "f"])
      assert {:error, {:storage_write, :enoent}} = TempFile.write(path, "x")
    end
  end

  defp eventually(fun, tries \\ 200) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(10) && eventually(fun, tries - 1)
    end
  end

  describe "the asynchronous usage log" do
    test "queueing a row for a writer that is not running raises, so the caller writes it" do
      # Not started here: the writer runs only where a test starts it.
      assert Process.whereis(RequestLog) == nil

      assert_raise ArgumentError, fn ->
        RequestLog.enqueue({Ecto.UUID.generate(), %{}, nil})
      end
    end

    test "a queued row reaches the writer" do
      start_supervised!(RequestLog)
      Sandbox.allow(TestRepo, self(), Process.whereis(RequestLog))
      ep = endpoint()
      uuid = UUIDv7.generate()

      assert :ok =
               RequestLog.enqueue(
                 {uuid, %{endpoint_uuid: ep.uuid, model: "a/b", request_type: "chat"}, nil}
               )

      RequestLog.flush()
      assert TestRepo.exists?(from(r in Request, where: r.uuid == ^uuid))
    end

    test "a reservation handed to the writer outlives the caller's process" do
      key = {:endpoint, Ecto.UUID.generate()}
      test_pid = self()

      {:ok, pid} =
        Task.start(fn ->
          Reservations.reserve([key], Decimal.new("1"), 0)
          send(test_pid, {:handed, Reservations.take_current()})
        end)

      mon = Process.monitor(pid)
      assert_receive {:handed, ref} when is_reference(ref)
      assert_receive {:DOWN, ^mon, :process, ^pid, _}
      # The sweep of the dead caller's reservations has run by the time the
      # process answers.
      _ = :sys.get_state(Reservations)

      assert Reservations.in_flight(key).requests == 1
      Reservations.release(ref)
      assert Reservations.in_flight(key).requests == 0
    end

    test "a reservation not handed over still ends with its caller" do
      key = {:endpoint, Ecto.UUID.generate()}
      test_pid = self()

      {:ok, pid} =
        Task.start(fn ->
          Reservations.reserve([key], Decimal.new("1"), 0)
          send(test_pid, :reserved)
        end)

      mon = Process.monitor(pid)
      assert_receive :reserved
      assert_receive {:DOWN, ^mon, :process, ^pid, _}
      # The server's own :DOWN comes from the caller, not from this process, so
      # no number of syncs with the server orders it before the read: wait.
      assert eventually(fn -> Reservations.in_flight(key).requests == 0 end)
    end
  end

  describe "ai.video_frames: a video that cannot be downloaded" do
    # A public address literal: no name is looked up.
    @url "https://93.184.216.34/clip.mp4"

    setup do
      Application.put_env(:phoenix_kit_ai, :req_options,
        plug: {Req.Test, __MODULE__},
        retry: false
      )

      on_exit(fn -> Application.delete_env(:phoenix_kit_ai, :req_options) end)
      :ok
    end

    defp frames, do: AutomationNodes.run_video_frames(%{}, %{"video" => @url}, %{node_id: "v"})

    test "a redirect with no Location is final: it fails the same way every time" do
      Req.Test.stub(__MODULE__, &Plug.Conn.send_resp(&1, 302, ""))

      assert {:error, {:fatal, {:fetch_failed, @url, :redirect_without_location}}} = frames()
    end

    test "a missing file is final" do
      Req.Test.stub(__MODULE__, &Plug.Conn.send_resp(&1, 404, ""))
      assert {:error, {:fatal, {:fetch_failed, @url, 404}}} = frames()
    end

    test "a server's or the network's trouble is retried" do
      Req.Test.stub(__MODULE__, &Plug.Conn.send_resp(&1, 503, ""))
      assert {:error, {:fetch_failed, @url, 503}} = frames()

      Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :econnrefused))
      assert {:error, {:fetch_failed, @url, %Req.TransportError{}}} = frames()
    end
  end

  defmodule RaisingAdapter do
    @moduledoc false
    @behaviour PhoenixKitAI.Translatable

    def resource_type, do: "ai_test_raising_fetch"
    def ai_translatables, do: [{resource_type(), __MODULE__}]

    @impl true
    def fetch(_type, _uuid), do: raise(ArgumentError, "the adapter's fetch blew up")

    @impl true
    def source_fields(_resource, _lang), do: %{}

    @impl true
    def put_translation(resource, _lang, _fields, _opts), do: {:ok, resource}
  end

  describe "a translation whose adapter raises while loading the record" do
    setup do
      :ok = PhoenixKit.ModuleRegistry.register(RaisingAdapter)
      on_exit(fn -> PhoenixKit.ModuleRegistry.unregister(RaisingAdapter) end)
      :ok = PhoenixKitAI.Translations.subscribe()
      :ok
    end

    defp job(uuid, attempt) do
      %Oban.Job{
        args: %{
          "resource_type" => RaisingAdapter.resource_type(),
          "resource_uuid" => uuid,
          "endpoint_uuid" => Ecto.UUID.generate(),
          "prompt_uuid" => Ecto.UUID.generate(),
          "source_lang" => "en",
          "target_lang" => "fr"
        },
        attempt: attempt,
        max_attempts: 3
      }
    end

    test "is retried while attempts remain" do
      assert_raise ArgumentError, fn -> TranslateWorker.perform(job(Ecto.UUID.generate(), 1)) end
    end

    test "ends with a failure event and an activity row on the last attempt" do
      uuid = Ecto.UUID.generate()

      assert {:discard, {:adapter_error, {:exception, _}}} =
               TranslateWorker.perform(job(uuid, 3))

      assert_receive {:ai_translation, :translation_failed,
                      %{resource_uuid: ^uuid, target_lang: "fr"}}

      assert_activity_logged("ai.translation_failed",
        resource_uuid: uuid,
        metadata_has: %{"reason" => "adapter_error", "reason_detail" => "exception"}
      )
    end
  end
end
