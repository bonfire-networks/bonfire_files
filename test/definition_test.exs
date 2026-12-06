# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.DefinitionTest do
  @moduledoc """
  What `use Bonfire.Files.Definition` gives an uploader: its versions, the default `transform/2`, `async/0` and `filename/2`, and none of Waffle's own functions. (`AuthBackgroundUploader` in bonfire_ui_me has no test here: it uses the same macro, so it is checked by compiling.)
  """
  use Bonfire.DataCase, async: true
  @moduletag :backend

  alias Bonfire.Files.{
    BannerUploader,
    DocumentUploader,
    EmojiUploader,
    IconUploader,
    ImageUploader,
    InstanceIconUploader,
    VideoUploader
  }

  @uploaders [
    {ImageUploader, [:default]},
    {BannerUploader, [:default]},
    {IconUploader, [:default]},
    {InstanceIconUploader, [:default]},
    {EmojiUploader, [:default]},
    {DocumentUploader, [:default, :thumbnail]},
    {VideoUploader, [:default, :thumbnail]}
  ]

  for {uploader, versions} <- @uploaders do
    describe "#{inspect(uploader)}" do
      test "versions/0 is as declared" do
        assert unquote(uploader).versions() == unquote(versions)
      end

      test "filename/2 is the name without the last extension" do
        assert unquote(uploader).filename(
                 :default,
                 {%Entrepot.LocalFile{file_name: "a.b.png"}, nil}
               ) ==
                 "a.b"
      end

      test "async/0 is true" do
        assert unquote(uploader).async() == true
      end

      test "has none of Waffle's functions" do
        Code.ensure_loaded!(unquote(uploader))
        refute function_exported?(unquote(uploader), :url, 2)
        refute function_exported?(unquote(uploader), :delete, 1)
        refute function_exported?(unquote(uploader), :__versions, 0)
      end
    end
  end

  # the catch-all after each uploader's own clauses
  for uploader <- [ImageUploader, VideoUploader, EmojiUploader] do
    test "#{inspect(uploader)}.transform/2 is :noaction for a file it has no clause for" do
      assert unquote(uploader).transform(:default, {%{file_name: "a.png"}, %{}}) == :noaction
    end
  end
end
