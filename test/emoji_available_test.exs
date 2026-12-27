# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.EmojiAvailableTest do
  @moduledoc "The custom emojis a picker offers: the user's and the instance's, without the archived and deleted ones."
  use Bonfire.DataCase, async: true
  @moduletag :backend

  import Bonfire.Files.Simulation
  alias Bonfire.Common.Settings
  alias Bonfire.Files.EmojiUploader

  defp add_emoji(user, label, shortcode) do
    {:ok, settings} = EmojiUploader.add_emoji(user, icon_file(), label, shortcode)
    current_user(settings)
  end

  test "lists the user's emojis with a name, a shortcode and an image" do
    me = fake_user!() |> add_emoji("Campfire", "campfire")

    assert [%{name: "Campfire", shortcode: ":campfire:", url: url}] = EmojiUploader.available(me)
    assert is_binary(url) and url != ""

    # loaded again, settings have another shape than just after a change
    assert [%{shortcode: ":campfire:"}] =
             me.id |> Bonfire.Me.Users.get_current() |> EmojiUploader.available()
  end

  test "lists the instance's emojis too" do
    Process.put([:bonfire, :custom_emoji], %{
      ":ours:" => %{label: "Ours", url: "/ours.png"}
    })

    assert [%{name: "Ours", shortcode: ":ours:", url: "/ours.png"}] =
             EmojiUploader.available(fake_user!())
  end

  test "tells emojis with the same label apart by their shortcode" do
    me =
      for {label, shortcode} <- [
            {"Party", "party_red"},
            {"party", "party_blue"},
            {"Campfire", "campfire"}
          ],
          reduce: fake_user!() do
        user ->
          # the setting alone: uploading the same test image again gives an emoji without a label
          {:ok, settings} =
            label
            |> EmojiUploader.prepare_meta(shortcode)
            |> EmojiUploader.put_setting(%{label: label, url: "/#{shortcode}.png"},
              current_user: user
            )

          current_user(settings)
      end

    assert ["Campfire", "party :party_blue:", "Party :party_red:"] =
             me |> EmojiUploader.available() |> Enum.map(& &1.name)
  end

  # labels that `Settings.put/3` would turn into a boolean, a number and an atom
  defp with_convertible_labels(user) do
    # named here so that the atom exists, whatever else is loaded
    assert is_atom(:party)

    for label <- ["true", "42", "party"], reduce: user do
      user ->
        {:ok, settings} =
          label
          |> EmojiUploader.prepare_meta("e_#{label}")
          |> EmojiUploader.put_setting(%{label: label, url: "/#{label}.png"}, current_user: user)

        current_user(settings)
    end
  end

  defp reload(user), do: Bonfire.Me.Users.get_current(user.id)

  defp stored_label(user, shortcode),
    do: Settings.get([:custom_emoji, shortcode], nil, user)[:label]

  test "keeps labels as text, also when they look like a number, a boolean or an atom" do
    me = with_convertible_labels(fake_user!())

    for user <- [me, reload(me)] do
      assert ["true", "42", "party"] =
               Enum.map([":e_true:", ":e_42:", ":e_party:"], &stored_label(user, &1))

      assert ["42", "party", "true"] = user |> EmojiUploader.available() |> Enum.map(& &1.name)
    end
  end

  test "archiving or deleting an emoji keeps the labels as text" do
    me = fake_user!() |> with_convertible_labels() |> reload()

    EmojiUploader.archive_emoji(nil, ":e_42:", me)
    me = reload(me)
    assert Settings.get([:custom_emoji, ":e_42:"], nil, me)[:archived] == true

    EmojiUploader.delete_emoji_permanently(nil, ":e_true:", me, current_user: me)
    me = reload(me)
    assert Settings.get([:custom_emoji, ":e_true:"], nil, me) == :deleted

    assert stored_label(me, ":e_42:") == "42"
    assert stored_label(me, ":e_party:") == "party"
    assert ["party"] = me |> EmojiUploader.available() |> Enum.map(& &1.name)
  end

  test "lists emojis whose label was stored as an atom or a number" do
    Process.put([:bonfire, :custom_emoji], %{
      ":a:" => %{label: :party, url: "/a.png"},
      ":b:" => %{label: 42, url: "/b.png"}
    })

    assert ["42", "party"] =
             fake_user!() |> EmojiUploader.available() |> Enum.map(& &1.name)
  end

  test "leaves out archived and deleted emojis" do
    me = fake_user!() |> add_emoji("Kept", "kept") |> add_emoji("Archived", "archived")

    {:ok, settings} =
      Settings.put([:custom_emoji, ":archived:", :archived], true, current_user: me)

    me = current_user(settings)
    {:ok, settings} = Settings.put([:custom_emoji, ":gone:"], :deleted, current_user: me)

    assert ["Kept"] =
             settings |> current_user() |> EmojiUploader.available() |> Enum.map(& &1.name)
  end

  test "is empty for someone without custom emojis, and for a guest" do
    assert EmojiUploader.available(fake_user!()) == []
    assert EmojiUploader.available(nil) == []
  end
end
