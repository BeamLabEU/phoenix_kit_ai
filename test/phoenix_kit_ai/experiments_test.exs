defmodule PhoenixKitAI.ExperimentsTest do
  use PhoenixKitAI.DataCase, async: false

  alias PhoenixKitAI.Experiments.Files

  alias PhoenixKit.Users.Auth.Scope

  alias PhoenixKitAI.{Experiments, MessageParts, Parts}
  alias PhoenixKitAI.Experiments.Experiment

  # A 1×1 PNG.
  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
       )

  # A short PCM WAV.
  @wav <<"RIFF", 36 + 3200::little-32, "WAVE", "fmt ", 16::little-32, 1::little-16, 1::little-16,
         16_000::little-32, 32_000::little-32, 2::little-16, 16::little-16, "data",
         3200::little-32, :binary.copy(<<7>>, 3200)::binary>>

  defmodule FakeFiles do
    @moduledoc false
    # Attachments by name, without storage; stored answers go to the test.
    def read(%{"name" => "photo.png"}), do: {:ok, png(), "image/png"}
    def read(%{"name" => "clip.wav"}), do: {:ok, wav(), "audio/wav"}
    def read(%{"name" => "note.wav"}), do: {:ok, wav(), "audio/wav"}

    def store_bytes(bytes, name, type, _user) do
      send(
        Application.get_env(:phoenix_kit_ai, :experiment_files_test_pid),
        {:stored, type, bytes}
      )

      {:ok,
       %{"file_uuid" => "stored-1", "name" => name, "content_type" => type, "kind" => "image"}}
    end

    defp png, do: Application.get_env(:phoenix_kit_ai, :experiment_files_png)
    defp wav, do: Application.get_env(:phoenix_kit_ai, :experiment_files_wav)
  end

  defp spoken_sse(words) do
    audio = %{"data" => Base.encode64(<<0, 1, 2, 3>>), "transcript" => words}

    "data: " <>
      Jason.encode!(%{"choices" => [%{"delta" => %{"audio" => audio}}]}) <>
      "\n\ndata: " <>
      Jason.encode!(%{"choices" => [], "usage" => %{"cost" => 0.0001}}) <>
      "\n\ndata: [DONE]\n\n"
  end

  defp use_files(test_pid) do
    Application.put_env(:phoenix_kit_ai, :experiment_files, FakeFiles)
    Application.put_env(:phoenix_kit_ai, :experiment_files_test_pid, test_pid)
    Application.put_env(:phoenix_kit_ai, :experiment_files_png, @png)
    Application.put_env(:phoenix_kit_ai, :experiment_files_wav, @wav)

    on_exit(fn ->
      for k <-
            ~w(experiment_files experiment_files_test_pid experiment_files_png experiment_files_wav)a,
          do: Application.delete_env(:phoenix_kit_ai, k)
    end)
  end

  defp attachment(name, type),
    do: %{
      "file_uuid" => Ecto.UUID.generate(),
      "name" => name,
      "content_type" => type,
      "kind" => Atom.to_string(Parts.kind(type)),
      "bytes" => 10
    }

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

  describe "chats" do
    test "each model keeps its own conversation; replies line up with the messages" do
      e = endpoint()

      {:ok, chat} =
        Experiments.start_chat(%{
          label: "Two models",
          input: %{"system" => "Be brief."},
          targets: [
            %{endpoint_uuid: e.uuid, model: "x/a"},
            %{endpoint_uuid: e.uuid, model: "x/b"}
          ]
        })

      assert chat.kind == "chat"
      assert chat.status == "done"

      call = fn _exp, r, turns, _media ->
        {:ok, %{output: "#{r.model} heard #{length(turns)}: #{List.last(turns)["text"]}"}}
      end

      {:ok, chat} = Experiments.send_turn(chat, %{"text" => "Hello"}, sync: true, call: call)
      {:ok, chat} = Experiments.send_turn(chat, %{"text" => "Again"}, sync: true, call: call)

      assert [%{"text" => "Hello"}, %{"text" => "Again"}] = chat.input["turns"]

      [a, b] = chat.results

      assert [%{"text" => "x/a heard 1: Hello"}, %{"text" => "x/a heard 2: Again"}] =
               a.output_json["replies"]

      assert [_, %{"text" => "x/b heard 2: Again"}] = b.output_json["replies"]
      assert chat.status == "done"
    end

    test "a second message while the first is answered is refused; nothing empty is sent" do
      e = endpoint()
      {:ok, chat} = Experiments.start_chat(%{targets: [%{endpoint_uuid: e.uuid}]})

      assert {:error, :empty_input} = Experiments.send_turn(chat, %{"text" => "  "})

      PhoenixKit.RepoHelper.repo().update_all(
        Ecto.Query.from(x in Experiment, where: x.uuid == ^chat.uuid),
        set: [status: "running"]
      )

      assert {:error, :busy} = Experiments.send_turn(chat, %{"text" => "Hi"}, sync: true)

      assert {:error, :not_a_chat} =
               Experiments.send_turn(%Experiment{kind: "compose"}, %{"text" => "Hi"})
    end

    test "the history filters by kind and searches a chat's messages" do
      e = endpoint()
      {:ok, chat} = Experiments.start_chat(%{targets: [%{endpoint_uuid: e.uuid}]})

      {:ok, _} =
        Experiments.send_turn(chat, %{"text" => "plywood question"},
          sync: true,
          call: fn _e, _r, _t, _m -> {:ok, %{output: "ok"}} end
        )

      {:ok, run} =
        Experiments.run(%{input: %{"message" => "Rate"}, targets: [%{endpoint_uuid: e.uuid}]},
          sync: true,
          call: &fake/3
        )

      assert [%{uuid: uuid}] = Experiments.list(kind: "chat")
      assert uuid == chat.uuid
      assert run.uuid in Enum.map(Experiments.list(kind: "compose"), & &1.uuid)
      assert [%{uuid: ^uuid}] = Experiments.list(q: "plywood")
    end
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

    test "an image answer: attached images are edited, the picture is kept and listed" do
      test_pid = self()
      use_files(test_pid)

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:post, conn.request_path, Jason.decode!(raw)})

        Req.Test.json(conn, %{
          "data" => [%{"b64_json" => Base.encode64(@png), "media_type" => "image/png"}]
        })
      end)

      e = endpoint()

      {:ok, exp} =
        Experiments.run(
          %{
            input: %{"message" => "Make the sky purple", "mode" => "image"},
            attachments: [attachment("photo.png", "image/png")],
            targets: [%{endpoint_uuid: e.uuid, model: "x/image-model"}]
          },
          sync: true
        )

      assert [%{status: "ok", output_json: %{"images" => [kept]}}] = exp.results
      assert kept["file_uuid"] == "stored-1"
      assert_received {:stored, "image/png", @png}
      assert_received {:post, "/api/v1/images", body}
      assert body["model"] == "x/image-model"
      assert body["prompt"] =~ "Make the sky purple"
    end

    test "an image answer with no image attached makes one; other media are refused" do
      test_pid = self()
      use_files(test_pid)

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:post, conn.request_path, Jason.decode!(raw)})
        Req.Test.json(conn, %{"data" => [%{"b64_json" => Base.encode64(@png)}]})
      end)

      e = endpoint()

      {:ok, made} =
        Experiments.run(
          %{
            input: %{"message" => "A red bicycle", "mode" => "image"},
            targets: [%{endpoint_uuid: e.uuid}]
          },
          sync: true
        )

      assert [%{status: "ok", output_json: %{"images" => [_]}}] = made.results
      assert_received {:post, "/api/v1/images", %{"prompt" => "A red bicycle"} = body}
      refute Map.has_key?(body, "input_references")

      {:ok, refused} =
        Experiments.run(
          %{
            input: %{"message" => "Draw this", "mode" => "image"},
            attachments: [attachment("note.wav", "audio/wav")],
            targets: [%{endpoint_uuid: e.uuid}]
          },
          sync: true
        )

      assert [
               %{
                 status: "skipped",
                 error: %{"message" => "Image answers take images and text only"}
               }
             ] =
               refused.results
    end

    test "an audio answer: each model speaks the message with its own model; the clip is kept" do
      test_pid = self()
      use_files(test_pid)

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:post, conn.request_path, Jason.decode!(raw)})

        audio = %{"data" => Base.encode64(<<0, 1, 2, 3>>), "transcript" => "Tere"}

        body =
          "data: " <>
            Jason.encode!(%{"choices" => [%{"delta" => %{"audio" => audio}}]}) <>
            "\n\ndata: " <>
            Jason.encode!(%{"choices" => [], "usage" => %{"cost" => 0.0001}}) <>
            "\n\ndata: [DONE]\n\n"

        Plug.Conn.send_resp(conn, 200, body)
      end)

      e = endpoint()

      {:ok, exp} =
        Experiments.run(
          %{
            input: %{
              "message" => "Tere tulemast",
              "mode" => "audio",
              "voice" => "alloy",
              "system" => "Speak slowly"
            },
            targets: [%{endpoint_uuid: e.uuid, model: "openai/gpt-audio-mini"}]
          },
          sync: true
        )

      assert [%{status: "ok", output: "Tere", output_json: %{"audio" => [kept]}} = r] =
               exp.results

      assert Decimal.equal?(r.cost, Decimal.new("0.0001"))
      assert kept["kind"] == "audio"
      assert_received {:stored, "audio/wav", <<"RIFF", _::binary>>}
      assert_received {:post, "/api/v1/chat/completions", body}
      assert body["model"] == "openai/gpt-audio-mini"
      assert body["audio"]["voice"] == "alloy"
      assert List.last(body["messages"])["content"] == "Tere tulemast"
    end

    test "an audio answer with an attachment is skipped: speech takes text only" do
      use_files(self())
      e = endpoint()

      {:ok, exp} =
        Experiments.run(
          %{
            input: %{"message" => "Read this", "mode" => "audio"},
            attachments: [attachment("photo.png", "image/png")],
            targets: [%{endpoint_uuid: e.uuid}]
          },
          sync: true
        )

      assert [%{status: "skipped", error: %{"message" => "Spoken answers take text only"}}] =
               exp.results
    end

    test "Audio on with a writing model: the answer is written, then read aloud" do
      test_pid = self()
      use_files(test_pid)

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)
        send(test_pid, {:post, body})

        if body["stream"] do
          Plug.Conn.send_resp(conn, 200, spoken_sse("Hello"))
        else
          Req.Test.json(conn, %{
            "choices" => [%{"message" => %{"role" => "assistant", "content" => "Hello"}}],
            "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 1, "cost" => 0.0002}
          })
        end
      end)

      e = endpoint()

      {:ok, exp} =
        Experiments.run(
          %{
            input: %{"message" => "Say hi", "outputs" => ["text", "audio"], "voice" => "coral"},
            targets: [%{endpoint_uuid: e.uuid, model: "x/writer"}]
          },
          sync: true
        )

      assert [%{status: "ok", output: "Hello", output_json: %{"audio" => [kept]}} = r] =
               exp.results

      assert kept["kind"] == "audio"
      assert Decimal.equal?(r.cost, Decimal.new("0.0003"))
      assert_received {:post, %{"model" => "x/writer"}}
      assert_received {:post, %{"model" => "openai/gpt-audio-mini", "stream" => true} = spoken}
      assert spoken["audio"]["voice"] == "coral"
      assert List.last(spoken["messages"])["content"] == "Hello"
      assert hd(spoken["messages"])["content"] =~ "Read the user's text aloud"
    end

    test "a speaking endpoint of its own reads the answer, with its own model" do
      test_pid = self()
      use_files(test_pid)

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)
        send(test_pid, {:post, body})

        if body["stream"] do
          Plug.Conn.send_resp(conn, 200, spoken_sse("Hello"))
        else
          Req.Test.json(conn, %{
            "choices" => [%{"message" => %{"role" => "assistant", "content" => "Hello"}}],
            "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 1}
          })
        end
      end)

      e = endpoint()
      reader = endpoint(%{name: "Reader", model: "openai/gpt-audio"})

      {:ok, exp} =
        Experiments.run(
          %{
            input: %{
              "message" => "Say hi",
              "outputs" => ["text", "audio"],
              "voice_source" => reader.uuid
            },
            targets: [%{endpoint_uuid: e.uuid, model: "x/writer"}]
          },
          sync: true
        )

      assert [%{status: "ok", output_json: %{"audio" => [_]}}] = exp.results
      assert_received {:post, %{"model" => "x/writer"}}
      assert_received {:post, %{"model" => "openai/gpt-audio", "stream" => true}}
    end

    test "a speaking model answers in its own voice, in one call" do
      test_pid = self()
      use_files(test_pid)

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:post, Jason.decode!(raw)})
        Plug.Conn.send_resp(conn, 200, spoken_sse("Hi there!"))
      end)

      e = endpoint()

      {:ok, exp} =
        Experiments.run(
          %{
            input: %{"message" => "Say hi", "system" => "Be brief", "outputs" => ["audio"]},
            targets: [%{endpoint_uuid: e.uuid, model: "openai/gpt-audio"}]
          },
          sync: true
        )

      assert [%{status: "ok", output: "Hi there!", output_json: %{"audio" => [_]}}] = exp.results
      assert_received {:post, body}
      refute_received {:post, _}

      assert body["messages"] == [
               %{"role" => "system", "content" => "Be brief"},
               %{"role" => "user", "content" => "Say hi"}
             ]

      {:ok, with_file} =
        Experiments.run(
          %{
            input: %{"message" => "What is this?", "outputs" => ["audio"]},
            attachments: [attachment("photo.png", "image/png")],
            targets: [%{endpoint_uuid: e.uuid, model: "openai/gpt-audio"}]
          },
          sync: true
        )

      assert [%{status: "skipped", error: %{"message" => "A speaking model answers text only"}}] =
               with_file.results
    end

    test "speech that fails keeps the written answer and says why" do
      use_files(self())

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)

        if Jason.decode!(raw)["stream"] do
          Req.Test.json(conn, %{"error" => %{"code" => 402, "message" => "Insufficient credits"}})
        else
          Req.Test.json(conn, %{
            "choices" => [%{"message" => %{"role" => "assistant", "content" => "Hello"}}]
          })
        end
      end)

      e = endpoint()

      {:ok, exp} =
        Experiments.run(
          %{
            input: %{"message" => "Say hi", "outputs" => ["text", "audio"]},
            targets: [%{endpoint_uuid: e.uuid, model: "x/writer"}]
          },
          sync: true
        )

      assert [%{status: "ok", output: "Hello", output_json: %{"audio_error" => reason}}] =
               exp.results

      assert is_binary(reason)
    end

    test "Text with Image asks OpenRouter's chat path, so words come with the pictures" do
      test_pid = self()
      use_files(test_pid)

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:post, conn.request_path, Jason.decode!(raw)})

        Req.Test.json(conn, %{
          "choices" => [
            %{
              "message" => %{
                "role" => "assistant",
                "content" => "A red bicycle by a wall.",
                "images" => [
                  %{
                    "type" => "image_url",
                    "image_url" => %{"url" => "data:image/png;base64," <> Base.encode64(@png)}
                  }
                ]
              }
            }
          ]
        })
      end)

      e = endpoint()

      {:ok, exp} =
        Experiments.run(
          %{
            input: %{"message" => "A red bicycle", "outputs" => ["text", "image"]},
            targets: [%{endpoint_uuid: e.uuid, model: "google/gemini-2.5-flash-image"}]
          },
          sync: true
        )

      assert [
               %{
                 status: "ok",
                 output: "A red bicycle by a wall.",
                 output_json: %{"images" => [_]}
               }
             ] =
               exp.results

      assert_received {:post, "/api/v1/chat/completions", body}
      assert body["modalities"] == ["image", "text"]
    end

    test "a transcript answer writes down the audio, with the message as instructions" do
      test_pid = self()
      use_files(test_pid)

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:post, conn.request_path, raw})

        Req.Test.json(conn, %{
          "choices" => [
            %{
              "message" => %{
                "role" => "assistant",
                "content" => ~s({"text": "Twenty sheets.", "language": "en"})
              }
            }
          ],
          "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5, "cost" => 0.0001}
        })
      end)

      e = endpoint()

      {:ok, exp} =
        Experiments.run(
          %{
            input: %{"message" => "Plywood order", "mode" => "transcript", "language" => "en"},
            attachments: [
              attachment("photo.png", "image/png"),
              attachment("clip.wav", "audio/wav")
            ],
            targets: [%{endpoint_uuid: e.uuid}]
          },
          sync: true
        )

      assert [%{status: "ok", output: "Twenty sheets.", output_json: %{"language" => "en"}}] =
               exp.results

      assert_received {:post, "/api/v1/chat/completions", raw}
      assert raw =~ "input_audio"
      assert raw =~ "Plywood order"
    end

    test "a chat sends each model its own conversation so far" do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)
        send(test_pid, {:messages, body["messages"]})

        Req.Test.json(conn, %{
          "choices" => [
            %{
              "message" => %{
                "role" => "assistant",
                "content" => "reply #{length(body["messages"])}"
              }
            }
          ],
          "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 2, "cost" => 0.0001}
        })
      end)

      e = endpoint()

      {:ok, chat} =
        Experiments.start_chat(%{
          input: %{"system" => "Be brief."},
          targets: [%{endpoint_uuid: e.uuid}]
        })

      {:ok, chat} = Experiments.send_turn(chat, %{"text" => "First"}, sync: true)
      {:ok, chat} = Experiments.send_turn(chat, %{"text" => "Second"}, sync: true)

      assert_received {:messages, [_system, _first]}

      assert_received {:messages,
                       [
                         %{"role" => "system"},
                         %{"role" => "user"},
                         %{"role" => "assistant", "content" => "reply 2"},
                         %{"role" => "user"}
                       ]}

      [r] = chat.results

      assert [%{"text" => "reply 2", "cost" => _}, %{"text" => "reply 4"}] =
               r.output_json["replies"]

      assert Decimal.gt?(r.cost, 0)
    end

    test "a reply added after live-call billing keeps the live spend in the cost" do
      Req.Test.stub(__MODULE__, fn conn ->
        Req.Test.json(conn, %{
          "choices" => [
            %{"message" => %{"role" => "assistant", "content" => "reply"}}
          ],
          "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 2, "cost" => 0.0001}
        })
      end)

      e = endpoint()

      {:ok, chat} =
        Experiments.start_chat(%{
          input: %{"system" => "Be brief."},
          targets: [%{endpoint_uuid: e.uuid}]
        })

      # What a live call bills into the result between turns (add_live_cost/2
      # increments the column; the replies never carry it).
      :ok = Experiments.add_live_cost(chat, Decimal.new("0.05"))

      {:ok, chat} = Experiments.send_turn(chat, %{"text" => "Hi"}, sync: true)

      [r] = chat.results

      # The reply's cost is ADDED to the live spend — recomputing the column
      # from the replies alone used to wipe it.
      assert Decimal.equal?(r.cost, Decimal.new("0.0501"))
    end

    test "a transcript answer without audio is skipped, not sent" do
      use_files(self())
      Req.Test.stub(__MODULE__, fn _conn -> flunk("no call expected") end)
      e = endpoint()

      {:ok, exp} =
        Experiments.run(
          %{
            input: %{"message" => "Hi", "mode" => "transcript"},
            attachments: [attachment("photo.png", "image/png")],
            targets: [%{endpoint_uuid: e.uuid}]
          },
          sync: true
        )

      assert [%{status: "skipped", error: %{"message" => "Needs an audio file or a voice note"}}] =
               exp.results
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
    scope = Scope.for_user(nil)
    assert {:error, :file_not_found} = Files.copy_in("not-a-uuid", scope)
    assert {:error, :file_not_found} = Files.copy_in(nil, scope)
  end
end
