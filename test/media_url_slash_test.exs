# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.MediaUrlSlashTest do
  @moduledoc """
  Trailing-slash handling for `Media.get_by_url/1`.

  The identity `path` (the canonical) stays EXACT: never slash-mangled, so two genuinely-different pages `/x` and `/x/` keep separate objects and each wins its own exact `get_by_path`. The `metadata["urls"]` list is only a lookup index, so its entries are slash-stripped, letting a guest on either `/post` or `/post/` find the one anchor.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend

  alias Bonfire.Files.Media

  test "an object stored from a URL WITH a trailing slash is found by the slash-less variant" do
    me = fake_user!()
    url = "https://blog.example.com/post/"

    assert media = Media.maybe_save(me, url, %{})
    assert media.path == url

    assert {:ok, %{id: id}} = Media.get_by_url("https://blog.example.com/post")
    assert id == media.id
    assert {:ok, %{id: ^id}} = Media.get_by_url(url)
  end

  test "an object stored WITHOUT a trailing slash is found by the slash variant" do
    me = fake_user!()
    url = "https://blog.example.com/post"

    assert media = Media.maybe_save(me, url, %{})
    assert media.path == url

    assert {:ok, %{id: id}} = Media.get_by_url("https://blog.example.com/post/")
    assert id == media.id
  end

  test "a media_uri differing from the canonical only by a trailing slash (and tracking) still resolves" do
    me = fake_user!()

    assert media =
             Media.maybe_save(me, "https://blog.example.com/page/?utm_source=x", %{
               canonical_url: "https://blog.example.com/canonical"
             })

    assert media.path == "https://blog.example.com/canonical"

    assert {:ok, %{id: id}} = Media.get_by_url("https://blog.example.com/page")
    assert id == media.id
    assert {:ok, %{id: ^id}} = Media.get_by_url("https://blog.example.com/page/")
  end

  test "exact canonical path wins, so two pages differing only by a trailing slash stay separate" do
    me = fake_user!()

    a = Media.maybe_save(me, "https://blog.example.com/x", %{})
    b = Media.maybe_save(me, "https://blog.example.com/x/", %{})

    refute a.id == b.id

    assert {:ok, %{id: a_id}} = Media.get_by_url("https://blog.example.com/x")
    assert a_id == a.id

    assert {:ok, %{id: b_id}} = Media.get_by_url("https://blog.example.com/x/")
    assert b_id == b.id
  end

  test "a url recorded only in metadata[\"urls\"] is found by get_by_url/1 (the indexed predicate)" do
    me = fake_user!()

    # the canonical becomes the `path`; the differing media_uri lands only in metadata["urls"], so this
    # drives get_by_source_url/1 — the `metadata -> 'urls' ? $1` predicate the partial GIN index serves
    media =
      Media.maybe_save(me, "https://blog.example.com/page?utm_x=1", %{
        canonical_url: "https://blog.example.com/canonical"
      })

    assert media.path == "https://blog.example.com/canonical"
    assert {:ok, %{id: id}} = Media.get_by_url("https://blog.example.com/page")
    assert id == media.id
  end

  describe "the metadata[\"urls\"] lookup" do
    import Ecto.Query

    defp repo_queries_while(fun) do
      repo = Bonfire.Common.Config.repo()
      event = repo.config()[:telemetry_prefix] ++ [:query]
      test_pid = self()
      handler_id = {__MODULE__, make_ref()}

      :telemetry.attach(
        handler_id,
        event,
        fn _event, _measurements, %{query: query}, _config ->
          if self() == test_pid, do: send(test_pid, {handler_id, query})
        end,
        nil
      )

      try do
        {fun.(), drain_queries(handler_id, [])}
      after
        :telemetry.detach(handler_id)
      end
    end

    defp drain_queries(handler_id, acc) do
      receive do
        {^handler_id, query} -> drain_queries(handler_id, [query | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end

    defp record_url(media, url) do
      Bonfire.Common.Config.repo().update_all(
        from(m in Media, where: m.id == ^media.id),
        set: [metadata: %{"urls" => [url]}]
      )
    end

    test "is sent without LIMIT or OFFSET, so the GIN index is not bypassed for a url nobody has posted" do
      assert {{:error, :not_found}, queries} =
               repo_queries_while(fn ->
                 Media.get_by_url("https://fresh.example.com/never-posted")
               end)

      assert [query] = Enum.filter(queries, &(&1 =~ "'urls'"))
      refute query =~ ~r/\bLIMIT\b/i
      refute query =~ ~r/\bOFFSET\b/i
    end

    test "a fresh url is not found" do
      assert {:error, :not_found} = Media.get_by_url("https://fresh.example.com/never-posted")
    end

    test "a soft-deleted row is not returned" do
      me = fake_user!()
      url = "https://blog.example.com/deleted-one"
      media = Media.maybe_save(me, "https://blog.example.com/deleted-canonical", %{})
      record_url(media, url)
      assert {:ok, %{id: id}} = Media.get_by_url(url)
      assert id == media.id

      Bonfire.Common.Config.repo().update_all(
        from(m in Media, where: m.id == ^media.id),
        set: [deleted_at: DateTime.utc_now()]
      )

      assert {:error, :not_found} = Media.get_by_url(url)
    end

    test "two rows recording the same url return one, without crashing" do
      me = fake_user!()
      url = "https://blog.example.com/shared-url"
      a = Media.maybe_save(me, "https://blog.example.com/shared-a", %{})
      b = Media.maybe_save(me, "https://blog.example.com/shared-b", %{})
      refute a.id == b.id
      record_url(a, url)
      record_url(b, url)

      assert {:ok, %{id: id}} = Media.get_by_url(url)
      assert id in [a.id, b.id]
    end
  end
end
