defmodule Macus.Docker.ComposeTest do
  use ExUnit.Case, async: true

  alias Macus.Docker.Compose

  test "only exact Compose prefixes are accepted before enrollment" do
    assert {:ok, "macus"} = Compose.prefix("{}")
    assert {:ok, "team_2"} = Compose.prefix(~s({"prefix":"team_2"}))
    assert {:ok, all} = Compose.prefix(Jason.encode!(%{"prefix" => String.duplicate("p", 32)}))
    assert byte_size(all) == 32

    for body <- [
          ~s({"prefix":"Uppercase"}),
          ~s({"prefix":"-not-a-project"}),
          ~s({"prefix":"x","prefix":"y"}),
          ~s({"prefix":null}),
          ~s({"project":"existing-project"}),
          Jason.encode!(%{"prefix" => String.duplicate("p", 33)})
        ] do
      assert {:error, :invalid_prefix} = Compose.prefix(body)
    end
  end

  test "only retained native placements require a qualified native target" do
    refute Compose.enrolled?(%{})
    refute Compose.enrolled?(%{compose_placements: %{"existing" => :nested}})
    assert Compose.enrolled?(%{compose_placements: %{"owned" => :native}})

    assert {:error, :compose_unavailable} =
             Compose.reserve(%{}, %{target: %{native: nil}}, "fixture", 0)
  end
end
