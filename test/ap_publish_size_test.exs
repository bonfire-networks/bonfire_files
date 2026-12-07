# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.ApPublishSizeTest do
  @moduledoc """
  An attachment we federate carries `size` (in bytes), so a receiver can refuse an oversized file before fetching it. A size of 0 or nil means unknown (as remote `Media` store it), so then the key is left out.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend

  alias Bonfire.Files
  alias Bonfire.Files.Media

  @types %{
    "image/jpeg" => "Image",
    "audio/mpeg" => "Audio",
    "video/mp4" => "Video",
    "application/pdf" => "Document"
  }

  defp media(media_type, size) do
    id = Needle.UID.generate(Media)

    %Media{
      id: id,
      creator_id: Needle.UID.generate(),
      path: "uploads/#{id}",
      media_type: media_type,
      size: size,
      metadata: %{}
    }
  end

  describe "the size recorded on upload is that of the stored file" do
    import Bonfire.Files.Simulation

    test "an image bigger than the image bounds, resized on upload" do
      assert {:ok, media} = fake_upload(image_file(), Bonfire.Files.ImageUploader)

      assert media.size == File.stat!(Files.local_path(nil, media)).size
    end

    # the control: a file that is not transformed keeps the size it was uploaded with
    test "a file that is not transformed" do
      assert {:ok, media} = fake_upload(pdf_file(), Bonfire.Files.DocumentUploader)

      assert media.size == File.stat!(Files.local_path(nil, media)).size
      assert media.size == File.stat!(pdf_file().path).size
    end
  end

  test "a size of nil leaves the key out" do
    for {media_type, type} <- @types do
      out = Files.ap_publish_activity(media(media_type, nil))

      assert %{"type" => ^type} = out
      refute Map.has_key?(out, "size")
    end
  end

  test "a size of 0 leaves the key out" do
    for {media_type, type} <- @types do
      out = Files.ap_publish_activity(media(media_type, 0))

      assert %{"type" => ^type} = out
      refute Map.has_key?(out, "size")
    end
  end

  test "a known size is sent as an integer" do
    for {media_type, type} <- @types do
      assert %{"type" => ^type, "size" => 1234 = size} =
               Files.ap_publish_activity(media(media_type, 1234))

      assert is_integer(size)
    end
  end

  # in the test env the recorded cutoff is epoch-zero (config/test.exs), so every id is after it; a legacy instance has a cutoff later than any media it has
  describe "media from before the cutoff recorded for the stored size" do
    @cutoffs Bonfire.Common.Settings.IdCutoffs

    setup do
      original = Application.get_env(:bonfire_common, @cutoffs)

      Application.put_env(
        :bonfire_common,
        @cutoffs,
        recorded: [media_stored_size_since: String.duplicate("Z", 26)]
      )

      on_exit(fn ->
        case original do
          nil -> Application.delete_env(:bonfire_common, @cutoffs)
          v -> Application.put_env(:bonfire_common, @cutoffs, v)
        end
      end)
    end

    test "send no size, even a known one" do
      for {media_type, type} <- @types do
        out = Files.ap_publish_activity(media(media_type, 1234))

        assert %{"type" => ^type} = out
        refute Map.has_key?(out, "size")
      end
    end
  end

  test "an instance with no cutoff recorded yet sends no size" do
    original = Application.get_env(:bonfire_common, Bonfire.Common.Settings.IdCutoffs)
    Application.put_env(:bonfire_common, Bonfire.Common.Settings.IdCutoffs, recorded: [])

    on_exit(fn ->
      case original do
        nil -> Application.delete_env(:bonfire_common, Bonfire.Common.Settings.IdCutoffs)
        v -> Application.put_env(:bonfire_common, Bonfire.Common.Settings.IdCutoffs, v)
      end
    end)

    for {media_type, type} <- @types do
      out = Files.ap_publish_activity(media(media_type, 1234))

      assert %{"type" => ^type} = out
      refute Map.has_key?(out, "size")
    end
  end

  test "the `size` term is declared in the JSON-LD context, with the namespace it uses" do
    assert %{"size" => %{"@id" => "pt:size"}, "pt" => _} =
             :object
             |> ActivityPub.Utils.make_json_ld_context_list()
             |> Enum.find(&(is_map(&1) and Map.has_key?(&1, "size")))
  end
end
