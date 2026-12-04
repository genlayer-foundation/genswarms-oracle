defmodule Genswarms.Oracle.SourceBlocklistTest do
  use ExUnit.Case, async: true

  alias Genswarms.Oracle.SourceBlocklist

  test "a prebuilt blocklist passes through enabled, never disabled()" do
    bl = SourceBlocklist.from_domains(["a.com"])
    assert SourceBlocklist.from_config!(bl) == bl
    assert SourceBlocklist.from_config!(%{source_blocklist: bl}) == bl
    assert SourceBlocklist.enabled?(SourceBlocklist.from_config!(bl))
  end

  test "nothing is denied by default (no hard-coded domains)" do
    bl = SourceBlocklist.from_config!(%{})
    refute SourceBlocklist.enabled?(bl)
    assert SourceBlocklist.count(bl) == 0

    for d <- ["wikipedia.org", "en.wikipedia.org", "x.com", "twitter.com", "reuters.com"] do
      assert SourceBlocklist.allowed?(bl, d), d
    end
  end

  test "invalid hosts are never allowed, even with the list disabled" do
    bl = SourceBlocklist.disabled()
    refute SourceBlocklist.allowed?(bl, "localhost")
    refute SourceBlocklist.allowed?(bl, "127.0.0.1")
    refute SourceBlocklist.allowed?(bl, "internal.local")
    assert SourceBlocklist.lookup(bl, "localhost") == :invalid
  end

  describe "file-backed blocklist" do
    setup do
      tmp =
        Path.join(System.tmp_dir!(), "oracle-blocklist-#{System.unique_integer([:positive])}.txt")

      File.write!(tmp, """
      # comments are ignored
      Twitter.com
      x.com
      t.co
      *.encyclopedia.example
      """)

      on_exit(fn -> File.rm(tmp) end)
      %{blocklist: SourceBlocklist.from_config!(%{source_blocklist_path: tmp})}
    end

    test "rejects root domains and all subdomains", %{blocklist: bl} do
      refute SourceBlocklist.allowed?(bl, "twitter.com")
      refute SourceBlocklist.allowed?(bl, "mobile.twitter.com")
      refute SourceBlocklist.allowed?(bl, "en.encyclopedia.example")
    end

    test "allows lookalikes and unlisted public domains", %{blocklist: bl} do
      assert SourceBlocklist.allowed?(bl, "not-twitter.com")
      assert SourceBlocklist.allowed?(bl, "encyclopedia.example.evil.test")
      assert SourceBlocklist.allowed?(bl, "reuters.com")
    end

    test "lookup reports the matched root", %{blocklist: bl} do
      assert SourceBlocklist.lookup(bl, "mobile.twitter.com") == {:blocked, "twitter.com"}
      assert SourceBlocklist.lookup(bl, "https://x.com/some/path") == {:blocked, "x.com"}
    end

    test "list keeps normalized order and filters", %{blocklist: bl} do
      assert SourceBlocklist.list(bl) == ["twitter.com", "x.com", "t.co", "encyclopedia.example"]
      assert SourceBlocklist.list(bl, query: "ency", limit: 10) == ["encyclopedia.example"]
    end
  end
end
