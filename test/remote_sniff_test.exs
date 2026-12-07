# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.RemoteSniffTest do
  @moduledoc """
  The first bytes of a remote file, written to a file, tell its type and, for an image, the size it declares, so a file that would be refused anyway is dropped after one chunk instead of after the whole download. With no definition given, the first bytes also choose the definition. Each test here gets only the head of a fixture.
  """
  use Bonfire.DataCase, async: true
  @moduletag :backend

  alias Bonfire.Files.{
    DocumentUploader,
    ImageUploader,
    RemoteChecks,
    TestAcceptedTypes,
    VideoUploader
  }

  @fixtures Path.expand("fixtures", __DIR__)

  # the image types that need a tool to be accepted are accepted for the test, where the machine has not got it
  setup do
    TestAcceptedTypes.accept(ImageUploader, [
      "image/webp",
      "image/heic",
      "image/heif",
      "image/avif"
    ])

    :ok
  end

  # the first `bytes` of a fixture, written to a file
  defp head(fixture, bytes \\ 4_096),
    do: head_of(File.read!(Path.join(@fixtures, fixture)), bytes)

  defp head_of(binary, bytes) do
    path = Path.join(System.tmp_dir!(), "sniff_#{System.unique_integer([:positive])}")
    File.write!(path, binary_part(binary, 0, min(bytes, byte_size(binary))))
    on_exit(fn -> File.rm(path) end)
    path
  end

  describe "the type found in the first bytes" do
    for {fixture, definition} <- [
          {"150.png", ImageUploader},
          {"tn_150.jpg", ImageUploader},
          {"gps/clean.webp", ImageUploader},
          {"animation.gif", ImageUploader},
          {"doc.pdf", DocumentUploader},
          {"spaghetti.mp4", VideoUploader}
        ] do
      test "#{fixture} is of the definition for its type, when none is given" do
        assert {:ok, unquote(definition)} = RemoteChecks.sniff(head(unquote(fixture)), nil)
      end

      test "#{fixture} passes for a definition that allows its type, which is the one returned" do
        assert {:ok, unquote(definition)} =
                 RemoteChecks.sniff(head(unquote(fixture)), unquote(definition))
      end
    end

    test "a type outside the definition's list is refused" do
      assert {:error, %Bonfire.Fail{code: :file_type_not_allowed}} =
               RemoteChecks.sniff(head("doc.pdf"), ImageUploader)

      assert {:error, %Bonfire.Fail{code: :file_type_not_allowed}} =
               RemoteChecks.sniff(head("150.png"), VideoUploader)
    end

    test "a type that no definition allows is refused, when none is given" do
      assert {:error, %Bonfire.Fail{code: :file_type_not_allowed}} =
               RemoteChecks.sniff(head("not-a-virus.exe"), nil)
    end

    for {fixture, name} <- [
          {"formats/gps.heic", "a HEIC"},
          {"formats/gps.avif", "an AVIF"},
          {"formats/anim.avif", "an animated AVIF (brand avis)"}
        ] do
      test "#{name} is named by its ftyp brand, so it is not taken for a video" do
        assert {:ok, ImageUploader} = RemoteChecks.sniff(head(unquote(fixture)), nil)
      end
    end
  end

  describe "the size an image declares" do
    test "a PNG that declares more pixels than the limit is refused from its first bytes" do
      huge = Bonfire.Files.TestImages.huge_png()
      assert byte_size(huge) > 64 * 1024

      assert {:error, "This image has too many pixels."} =
               RemoteChecks.sniff(head_of(huge, 64 * 1024), ImageUploader)

      assert {:error, "This image has too many pixels."} =
               RemoteChecks.sniff(head_of(huge, 64 * 1024), nil)
    end

    test "control: a PNG that declares a normal size passes" do
      assert {:ok, ImageUploader} = RemoteChecks.sniff(head("600x800.png"), ImageUploader)
    end

    test "an APNG is refused when its size from the header is over the box, as when it is stored" do
      Process.put([:bonfire_files, ImageUploader, :max_width], 100)
      Process.put([:bonfire_files, ImageUploader, :max_height], 100)

      assert {:error, %Bonfire.Fail{code: :apng_too_big}} =
               RemoteChecks.sniff(head("apng/anim_256.png"), ImageUploader)

      assert {:error, %Bonfire.Fail{code: :apng_too_big}} =
               RemoteChecks.sniff(head("apng/anim_256.png"), nil)

      assert {:ok, ImageUploader} = RemoteChecks.sniff(head("apng/anim_64.png"), ImageUploader)
    end
  end

  describe "a head that cannot say" do
    test "a PNG cut inside its header passes on to the checks on the whole file" do
      assert {:ok, ImageUploader} = RemoteChecks.sniff(head("600x800.png", 30), ImageUploader)
      assert {:ok, ImageUploader} = RemoteChecks.sniff(head("600x800.png", 30), nil)
    end

    test "an empty head has no verdict, and passes on" do
      assert {:ok, ImageUploader} = RemoteChecks.sniff(head_of(<<>>, 0), ImageUploader)
      assert {:ok, nil} = RemoteChecks.sniff(head_of(<<>>, 0), nil)
    end
  end
end
