defmodule PhoenixKitAI.LabCleanupTest do
  @moduledoc """
  The Lab's history can be cleared by hand: one item with its files, or a
  person's own old items at once (starred ones kept). Nothing is deleted
  by itself. The Lab's calls and files go by its own name.
  """
  use PhoenixKitAI.DataCase, async: false

  import Ecto.Query

  alias PhoenixKit.Modules.Storage.Libraries
  alias PhoenixKit.Test.Fixtures
  alias PhoenixKitAI.Experiments
  alias PhoenixKitAI.Experiments.{Experiment, Files, Result}

  defmodule TrashFiles do
    @moduledoc false
    # Trashing goes to the test instead of Storage.
    def trash(uuid) do
      send(Application.get_env(:phoenix_kit_ai, :lab_cleanup_test_pid), {:trashed, uuid})
      :ok
    end
  end

  setup do
    Application.put_env(:phoenix_kit_ai, :experiment_files, TrashFiles)
    Application.put_env(:phoenix_kit_ai, :lab_cleanup_test_pid, self())

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_ai, :experiment_files)
      Application.delete_env(:phoenix_kit_ai, :lab_cleanup_test_pid)
    end)

    :ok
  end

  defp file(uuid), do: %{"file_uuid" => uuid, "name" => "a.png", "kind" => "image"}

  defp item(attrs) do
    days_ago = Map.get(attrs, :days_ago, 0)

    at =
      NaiveDateTime.utc_now()
      |> NaiveDateTime.add(-days_ago * 86_400)
      |> NaiveDateTime.truncate(:second)

    exp =
      Repo.insert!(%Experiment{
        kind: "compose",
        user_uuid: Map.get(attrs, :user),
        starred: Map.get(attrs, :starred, false),
        attachments: Map.get(attrs, :attachments, []),
        input: %{"message" => "hi"},
        status: "done",
        inserted_at: at,
        updated_at: at
      })

    for images <- List.wrap(Map.get(attrs, :answer_images)) do
      Repo.insert!(%Result{
        experiment_uuid: exp.uuid,
        position: 0,
        status: "ok",
        output_json: %{"images" => images}
      })
    end

    exp
  end

  describe "delete/2" do
    test "without files: true, every file stays" do
      exp = item(%{attachments: [file("f-1")]})
      assert :ok = Experiments.delete(exp)
      refute_received {:trashed, _}
    end

    test "with files: true, the files only it used are trashed, a shared one stays" do
      exp =
        item(%{
          attachments: [file("own-1"), file("shared-1")],
          answer_images: [[file("drawn-1")]]
        })

      _rerun = item(%{attachments: [file("shared-1")]})

      assert {:ok, 2} = Experiments.delete(Experiments.get(exp.uuid), files: true)
      assert_received {:trashed, "own-1"}
      assert_received {:trashed, "drawn-1"}
      refute_received {:trashed, "shared-1"}
    end
  end

  describe "delete/2 with files" do
    test "reads the item again: a page's copy can be older than its files" do
      stale = item(%{})
      turns = [%{"text" => "hi", "attachments" => [file("late-1")]}]

      Repo.update_all(from(e in Experiment, where: e.uuid == ^stale.uuid),
        set: [input: %{"turns" => turns}]
      )

      assert {:ok, 1} = Experiments.delete(stale, files: true)
      assert_received {:trashed, "late-1"}
    end

    test "a marked-up image's original goes too, unless another item uses it" do
      marked = Map.put(file("marked-1"), "marked_from", "original-1")
      first = item(%{attachments: [marked]})
      second = item(%{attachments: [Map.put(file("marked-2"), "marked_from", "original-1")]})

      assert {:ok, 1} = Experiments.delete(first, files: true)
      assert_received {:trashed, "marked-1"}
      refute_received {:trashed, "original-1"}

      assert {:ok, 2} = Experiments.delete(second, files: true)
      assert_received {:trashed, "original-1"}
    end

    test "a file an answer or a chat message of another item uses stays" do
      exp = item(%{attachments: [file("in-answer"), file("in-chat"), file("alone")]})
      item(%{answer_images: [[file("in-answer")]]})
      chat = item(%{})
      turns = [%{"text" => "hi", "attachments" => [file("in-chat")]}]

      Repo.update_all(from(e in Experiment, where: e.uuid == ^chat.uuid),
        set: [input: %{"turns" => turns}]
      )

      assert {:ok, 1} = Experiments.delete(exp, files: true)
      assert_received {:trashed, "alone"}
    end
  end

  describe "delete_older/3" do
    test "an old chat that got a message since stays" do
      me = Fixtures.user_fixture().uuid
      chat = item(%{user: me, days_ago: 40})
      now = NaiveDateTime.truncate(NaiveDateTime.utc_now(), :second)
      Repo.update_all(from(e in Experiment, where: e.uuid == ^chat.uuid), set: [updated_at: now])

      assert {:ok, %{deleted: 0}} = Experiments.delete_older(me, 30, files: true)
      assert Experiments.get(chat.uuid)
    end

    test "deletes the person's own unstarred items past the age, nothing else" do
      me = Fixtures.user_fixture().uuid
      other = Fixtures.user_fixture().uuid

      old = item(%{user: me, days_ago: 40, attachments: [file("old-1")]})
      starred = item(%{user: me, days_ago: 40, starred: true})
      recent = item(%{user: me, days_ago: 5})
      theirs = item(%{user: other, days_ago: 40})

      assert {:ok, %{deleted: 1, trashed: 0}} = Experiments.delete_older(me, 30)

      refute Experiments.get(old.uuid)
      assert Experiments.get(starred.uuid)
      assert Experiments.get(recent.uuid)
      assert Experiments.get(theirs.uuid)
      refute_received {:trashed, _}
    end

    test "with files: true, their unused files are trashed too" do
      me = Fixtures.user_fixture().uuid
      item(%{user: me, days_ago: 40, attachments: [file("old-2")]})

      assert {:ok, %{deleted: 1, trashed: 1}} = Experiments.delete_older(me, 30, files: true)
      assert_received {:trashed, "old-2"}
    end

    test "a bad age or no person deletes nothing" do
      me = Fixtures.user_fixture().uuid
      exp = item(%{user: me, days_ago: 40})

      assert {:ok, %{deleted: 0}} = Experiments.delete_older(me, 0)
      assert {:ok, %{deleted: 0}} = Experiments.delete_older(nil, 30)
      assert Experiments.get(exp.uuid)
    end
  end

  describe "the Lab's name" do
    setup do
      Application.delete_env(:phoenix_kit_ai, :experiment_files)
      :ok
    end

    test "a new library is named AI Lab" do
      assert {:ok, lib} = Files.library()
      assert lib.name == "AI Lab"
    end

    test "a library made as AI Playground is renamed AI Lab, same slug" do
      {:ok, old} =
        Libraries.create_system_library(%{
          "name" => "AI Playground",
          "slug" => Files.library_slug()
        })

      assert {:ok, lib} = Files.library()
      assert lib.uuid == old.uuid
      assert Libraries.get_library(old.uuid).name == "AI Lab"
    end

    test "a trashed file used by a new run comes out of the trash" do
      {:ok, lib} = Files.library()
      user = Fixtures.user_fixture().uuid

      stored =
        Repo.insert!(%PhoenixKit.Modules.Storage.File{
          original_file_name: "a.png",
          file_name: "a.png",
          mime_type: "image/png",
          file_type: "image",
          ext: "png",
          size: 1,
          file_checksum: "c1",
          user_file_checksum: "u1",
          status: "active",
          user_uuid: user,
          library_uuid: lib.uuid
        })

      assert :ok = Files.trash(stored.uuid)
      assert Repo.reload!(stored).status == "trashed"

      {:ok, _} =
        Experiments.run(
          %{
            input: %{"message" => "again"},
            attachments: [file(stored.uuid)],
            targets: [%{endpoint_uuid: UUIDv7.generate()}]
          },
          sync: true
        )

      assert Repo.reload!(stored).status == "active"
    end

    test "the Lab's calls are the task named Lab" do
      spec = Enum.find(PhoenixKitAI.ai_tasks(), &(&1.key == "ai.playground"))
      assert spec.label == "Lab"
    end
  end
end
