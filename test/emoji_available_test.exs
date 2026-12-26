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

  test "leaves out archived and deleted emojis" do
    me = fake_user!() |> add_emoji("Kept", "kept") |> add_emoji("Archived", "archived")

    {:ok, settings} =
      Settings.put([:custom_emoji, ":archived:", :archived], true, current_user: me)

    me = current_user(settings)
    {:ok, settings} = Settings.put([:custom_emoji, ":gone:"], :deleted, current_user: me)

    assert ["Kept"] = settings |> current_user() |> EmojiUploader.available() |> Enum.map(& &1.name)
  end

  test "is empty for someone without custom emojis, and for a guest" do
    assert EmojiUploader.available(fake_user!()) == []
    assert EmojiUploader.available(nil) == []
  end
end
