defmodule PhoenixKitAI.Web.LabSkeletonTest do
  @moduledoc """
  The Lab's placeholders: an answer's skeleton is shaped like what is
  coming, and a picture holds its own shape before it loads.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias PhoenixKitAI.Web.Lab

  test "the skeleton has a square for a picture, a bar for audio, lines for text" do
    html = render_component(&Lab.answer_skeleton/1, outputs: ["text", "image", "audio"])
    assert html =~ "aspect-square"
    assert html =~ "h-10"
    assert html =~ "h-3"

    text_only = render_component(&Lab.answer_skeleton/1, outputs: ["text"])
    refute text_only =~ "aspect-square"
    refute text_only =~ "h-10"
  end

  test "a picture is held at its own shape, never larger than it is" do
    wide =
      render_component(&Lab.picture/1, img: %{"width" => 1024, "height" => 512}, src: "/a.png")

    assert wide =~ ~s(width="384")
    assert wide =~ ~s(height="192")

    small =
      render_component(&Lab.picture/1, img: %{"width" => 100, "height" => 80}, src: "/a.png")

    assert small =~ ~s(width="100")
    assert small =~ ~s(height="80")

    unknown = render_component(&Lab.picture/1, img: %{"name" => "x.png"}, src: "/a.png")
    assert unknown =~ ~s(width="256")
    assert unknown =~ ~s(height="256")
  end
end
