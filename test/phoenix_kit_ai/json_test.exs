defmodule PhoenixKitAI.JsonTest do
  use ExUnit.Case, async: true

  alias PhoenixKitAI.Json

  test "encode/1 answers an error for what JSON cannot carry" do
    assert Json.encode(%{"a" => nil}) == {:ok, ~s({"a":null})}

    for bad <- [<<255>>, {1, 2}, self()] do
      assert {:error, %_{}} = Json.encode(%{"a" => [bad]})
    end
  end

  test "decode/1 answers an error for a number too large to hold" do
    assert Json.decode(~s([1])) == {:ok, [1]}
    assert {:error, _} = Json.decode("{")
    assert Json.decode(String.duplicate("9", 2_000_000)) == {:error, :number_too_large}
  end

  test "encode_pretty!/1 writes structs by their encoder" do
    assert Json.encode_pretty!(%{on: ~D[2026-01-02], n: [1]}) ==
             "{\n  \"n\": [\n    1\n  ],\n  \"on\": \"2026-01-02\"\n}"
  end
end
