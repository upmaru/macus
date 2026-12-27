defmodule Macus.ExOS.ExecutionsTest do
  use ExUnit.Case, async: true

  alias Macus.ExOS.Executions

  @dispatch %{
    dispatch_id: "d",
    nonce: "n",
    operation: "incus_instance_create",
    contract_version: "1"
  }

  # A binding from before an update must still find its request. If this
  # fails, a repeated call would be refused as a changed one.
  test "the body of a dispatch is always the same" do
    input = %{"name" => "web", "config" => %{"b" => [1, 1.5, nil], "a" => "ü/<\"\n"}, "é" => true}

    assert Executions.body(@dispatch, input) ==
             ~S({"dispatch_id":"d","nonce":"n","steps":[{"contract_version":"1",) <>
               ~S("input":{"config":{"a":"ü/<\"\n","b":[1,1.5,null]},"name":"web","é":true},) <>
               ~S("operation_id":"incus_instance_create","step_id":"1"}]})
  end

  test "keys are in order however many there are" do
    keys = for n <- 1..100, do: "key-#{n}"
    [input] = Regex.run(~r/"input":\{(.*?)\}/, body(keys), capture: :all_but_first)
    assert Regex.scan(~r/key-\d+/, input) |> List.flatten() == Enum.sort(keys)
    assert body(keys) == body(Enum.reverse(keys))
  end

  test "every dispatch is a new one" do
    [first, second] = for _ <- 1..2, do: Executions.dispatch("op", "1")
    assert first.dispatch_id != second.dispatch_id
    assert first.nonce != second.nonce
    assert byte_size(first.nonce) == 22
  end

  defp body(keys), do: Executions.body(@dispatch, %{"config" => Map.new(keys, &{&1, "v"})})
end
