defmodule Macus.Docker.SharesTest do
  use ExUnit.Case, async: true

  alias Macus.Docker.Shares

  setup do
    root = Path.join(System.tmp_dir!(), "macus-shares-#{System.unique_integer([:positive])}")
    src = Path.join(root, "src")
    docs = Path.join(root, "Documents")
    File.mkdir_p!(Path.join(src, "app"))
    File.mkdir_p!(docs)
    on_exit(fn -> File.rm_rf!(root) end)

    # Resolve the fixture's own root first: macOS's /tmp is itself a link.
    {:ok, real_root} = Shares.resolve(root)
    src = Path.join(real_root, "src")

    shares =
      Shares.parse([
        %{"name" => "src", "path" => src, "read_only" => false},
        %{"name" => "docs-ro", "path" => Path.join(real_root, "ro")}
      ])

    File.mkdir_p!(Path.join(real_root, "ro"))
    %{root: real_root, src: src, docs: Path.join(real_root, "Documents"), shares: shares}
  end

  test "a source inside a share maps to the share's guest path", context do
    assert Shares.map_source(context.shares, Path.join(context.src, "app")) ==
             {:ok, "/mnt/tama-shares/src/app"}

    assert Shares.map_source(context.shares, context.src) == {:ok, "/mnt/tama-shares/src"}
  end

  test "a source that does not exist yet is checked through its existing ancestor", context do
    assert Shares.map_source(context.shares, Path.join(context.src, "app/new/dir")) ==
             {:ok, "/mnt/tama-shares/src/app/new/dir"}
  end

  test "sources outside every share are denied", context do
    assert Shares.map_source(context.shares, context.docs) == :deny
    assert Shares.map_source(context.shares, "/") == :deny
    # A sibling whose name starts with the share's is not inside it.
    File.mkdir_p!(context.src <> "-other")
    assert Shares.map_source(context.shares, context.src <> "-other") == :deny
  end

  test "relative and non-normalized sources are denied", context do
    for source <- [
          "src/app",
          "./app",
          Path.join(context.src, "app/../../Documents"),
          Path.join(context.src, "./app"),
          context.src <> "//app",
          Path.join(context.src, "app") <> "/",
          context.src <> "/app" <> <<0>>
        ] do
      assert Shares.map_source(context.shares, source) == :deny, source
    end
  end

  test "a symbolic link that leaves a share is denied, one that stays is followed", context do
    escape = Path.join(context.src, "escape")
    File.ln_s!(context.docs, escape)
    assert Shares.map_source(context.shares, escape) == :deny
    assert Shares.map_source(context.shares, Path.join(escape, "child")) == :deny

    relative = Path.join(context.src, "relative-escape")
    File.ln_s!("../Documents", relative)
    assert Shares.map_source(context.shares, relative) == :deny

    # A link that stays maps to its target, so the guest needs no link: an
    # absolute link names a macOS path the guest cannot follow.
    inside = Path.join(context.src, "inside")
    File.ln_s!("app", inside)
    assert Shares.map_source(context.shares, inside) == {:ok, "/mnt/tama-shares/src/app"}

    absolute = Path.join(context.src, "absolute")
    File.ln_s!(Path.join(context.src, "app"), absolute)
    assert Shares.map_source(context.shares, absolute) == {:ok, "/mnt/tama-shares/src/app"}

    assert Shares.map_source(context.shares, Path.join(absolute, "new/file")) ==
             {:ok, "/mnt/tama-shares/src/app/new/file"}
  end

  test "a dangling link is checked by its target, not its own name", context do
    # The target is missing on the Mac but may exist in the engine, which
    # would follow the link out of the share.
    outside = Path.join(context.root, "outside/missing")
    dangling = Path.join(context.src, "dangling")
    File.ln_s!(outside, dangling)
    assert Shares.map_source(context.shares, dangling) == :deny
    assert Shares.map_source(context.shares, Path.join(dangling, "child")) == :deny

    relative = Path.join(context.src, "dangling-relative")
    File.ln_s!("../outside/missing", relative)
    assert Shares.map_source(context.shares, relative) == :deny

    # A dangling link whose target would be inside the share maps to it.
    inside = Path.join(context.src, "dangling-inside")
    File.ln_s!("app/later", inside)
    assert Shares.map_source(context.shares, inside) == {:ok, "/mnt/tama-shares/src/app/later"}

    # Where a missing target's path still climbs, it is refused.
    climbing = Path.join(context.src, "climbing")
    File.ln_s!("not-yet/../../Documents", climbing)
    assert Shares.map_source(context.shares, climbing) == :deny
  end

  test "each share is an engine disk device at its guest mount, read-only when the share is",
       context do
    assert Shares.devices(context.shares) == %{
             "macus-share-src" => %{
               "type" => "disk",
               "source" => "/mnt/tama-shares/src",
               "path" => "/mnt/tama-shares/src",
               "readonly" => "false"
             },
             "macus-share-docs-ro" => %{
               "type" => "disk",
               "source" => "/mnt/tama-shares/docs-ro",
               "path" => "/mnt/tama-shares/docs-ro",
               "readonly" => "true"
             }
           }
  end

  test "malformed share entries are dropped, never widening access" do
    assert Shares.parse([
             %{"name" => "../x", "path" => "/x"},
             %{"name" => "ok", "path" => "relative"},
             %{"name" => "ok", "path" => "/a/../b"},
             "junk"
           ]) == []

    assert Shares.parse(nil) == []
  end
end
