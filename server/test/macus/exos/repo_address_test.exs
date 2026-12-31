defmodule Macus.ExOS.RepoAddressTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Macus.ExOS.RepoAddress

  @refusals [:one_input, :too_long, :link, :characters, :parts]
  @secret "hunter2-ghp-5Tq"

  defp repository(text), do: RepoAddress.read(%{"repository" => text}, "claude")
  defp folder(text, agent \\ "claude"), do: RepoAddress.read(%{"folder" => text}, agent)

  defp address(text) do
    assert {:ok, %RepoAddress{kind: :repository, agent: nil, address: address}} = repository(text)
    address
  end

  test "a repository has its host, small letters and no .git" do
    for {text, address} <- [
          {"upmaru/macus", "github.com/upmaru/macus"},
          {"github.com/upmaru/macus", "github.com/upmaru/macus"},
          {"GitHub.com/Upmaru/Macus.git", "github.com/upmaru/macus"},
          {"upmaru/macus.GIT", "github.com/upmaru/macus"},
          {"gitlab.example.com/team/tools/api", "gitlab.example.com/team/tools/api"},
          {"team/tools/api", "github.com/team/tools/api"},
          {"a/my_app.js", "github.com/a/my_app.js"},
          {"a/legit", "github.com/a/legit"},
          {"a/_", "github.com/a/_"}
        ],
        do: assert(address(text) == address)
  end

  test "an address that was read is the same when it is read again" do
    for text <- ["upmaru/macus", "a/b.git.git", "gitlab.example.com/A/B/c.git"] do
      address = address(text)
      assert address(address) == address
    end

    assert address("a/b.git.git") == "github.com/a/b"
  end

  test "a folder is its own name and belongs to its agent" do
    assert folder("Notes") ==
             {:ok, %RepoAddress{kind: :folder, address: "notes", agent: "claude"}}

    assert folder("notes", "claude") == folder("notes.git", "claude")
    assert folder("notes", "claude") != folder("notes", "codex")
    assert folder("claude/notes") == {:error, :characters}
    assert folder("/Users/somebody/notes") == {:error, :characters}
  end

  test "what names nothing is refused" do
    for text <- [
          "macus",
          "github.com",
          "github.com/upmaru",
          "/upmaru/macus",
          "upmaru/macus/",
          "upmaru//macus",
          "upmaru/..",
          "upmaru/./macus",
          "../upmaru/macus",
          "upmaru/.git",
          "github.com./upmaru/macus",
          ".github.com/upmaru/macus",
          "git..example/upmaru/macus"
        ],
        do: assert({text, repository(text)} == {text, {:error, :parts}})

    for text <- [".", "..", ".git"], do: assert(folder(text) == {:error, :parts})
  end

  test "links are refused" do
    for text <- [
          "https://github.com/upmaru/macus",
          "ssh://github.com/upmaru/macus",
          "git@github.com:upmaru/macus.git",
          "upmaru/macus?token=x"
        ] do
      assert repository(text) == {:error, :link}
      assert folder(text) == {:error, :link}
    end
  end

  test "each other character is refused, wherever it is" do
    allowed = Enum.concat([?a..?z, ?A..?Z, ?0..?9, ~c"._-"])

    for byte <- 0..255, byte not in allowed, byte not in ~c"@?" do
      text = "a" <> <<byte>> <> "b"
      assert folder(text) == {:error, :characters}
      if byte != ?/, do: assert(repository("upmaru/" <> text) == {:error, :characters})
      # One at the end is not overlooked either.
      assert folder("a" <> <<byte>>) == {:error, :characters}
      if byte != ?/, do: assert(repository("b/a" <> <<byte>>) == {:error, :characters})
    end

    # Letters that look like one of a to z, or become one in small letters.
    for text <- ["upmaru/m\u00FCsli", "upmaru/\uFF4Dacus", "upmaru/ma\u0441us", "upmaru/\u212A"],
        do: assert(repository(text) == {:error, :characters})
  end

  test "at most 255 bytes, for a repository with its host" do
    assert {:ok, _} = folder(String.duplicate("a", 255))
    assert folder(String.duplicate("a", 256)) == {:error, :too_long}

    longest = String.duplicate("a", 255 - byte_size("github.com/b/"))
    assert byte_size(address("b/" <> longest)) == 255
    assert repository("b/a" <> longest) == {:error, :too_long}
    assert repository("github.com/b/a" <> longest) == {:error, :too_long}
  end

  test "exactly one input" do
    for input <- [
          %{},
          %{"repository" => "a/b", "folder" => "b"},
          %{"repository" => "a/b", "folder" => nil},
          %{"repository" => "a/b", "path" => "b"},
          %{"folder" => "b", "path" => "b"},
          %{"repository" => nil},
          %{"repository" => ""},
          %{"folder" => ""},
          %{"folder" => ["notes"]},
          %{"repository" => 1},
          %{repository: "a/b"},
          "a/b",
          nil
        ],
        do: assert(RepoAddress.read(input, "claude") == {:error, :one_input})
  end

  # What an agent could send from its Git configuration.
  defp with_password do
    links = [
      "https://somebody:#{@secret}@github.com/upmaru/macus.git",
      "https://#{@secret}@github.com/upmaru/macus",
      "https://github.com/upmaru/macus?access_token=#{@secret}",
      "somebody:#{@secret}@github.com/upmaru/macus",
      "somebody:#{@secret}/upmaru/macus",
      "https:/#{@secret}/upmaru/macus#",
      "upmaru/macus #{@secret}",
      "#{@secret}\0/macus",
      <<@secret, 0xFF, "/macus">>,
      "github.com/#{@secret}",
      @secret <> "://" <> String.duplicate("a", 300)
    ]

    for(name <- ["repository", "folder"], link <- links, do: %{name => link}) ++
      [
        %{"repository" => @secret, "folder" => @secret},
        %{"repository" => [@secret]},
        %{"repository" => %{"url" => @secret}},
        %{"url" => @secret},
        %{repository: @secret},
        String.to_charlist(@secret),
        @secret
      ]
  end

  test "a password is in no answer and in no log" do
    log =
      capture_log(fn ->
        for input <- with_password() do
          assert {:error, refusal} = RepoAddress.read(input, "claude")
          assert refusal in @refusals
        end
      end)

    assert log == ""
  end

  test "a password is in no crash report" do
    Process.flag(:trap_exit, true)

    for input <- with_password() do
      log =
        capture_log(fn ->
          # A caller that is wrong about the input, so that the refusal crashes it.
          {:ok, pid} = Task.start_link(fn -> {:ok, _} = RepoAddress.read(input, "claude") end)

          receive do
            {:EXIT, ^pid, reason} ->
              refute_password(inspect(reason, limit: :infinity, printable_limit: :infinity))
          after
            5_000 -> flunk("The caller did not exit in time")
          end
        end)

      refute_password(log)

      unless log =~ "MatchError" or log =~ "no match of right hand side",
        do: flunk("The expected match failure was not logged")
    end
  end

  # A failing assertion must not print the crash report or the exit reason.
  defp refute_password(text) do
    bytes = inspect(String.to_charlist(@secret), charlists: :as_lists)
    if String.contains?(text, [@secret, bytes]), do: flunk("The password was disclosed")
  end
end
