# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.RemoteHeadersTest do
  @moduledoc """
  What a remote file's response headers say decides whether its body is worth downloading: its status, its Content-Type (parameters and aliases of an allowed type pass, a type that is not allowed is refused, and the types a misconfigured server sends are left to the check on the first bytes) and its declared size. With no definition given, the types and the largest size of all the definitions apply.
  """
  use Bonfire.DataCase, async: true
  @moduletag :backend

  alias Bonfire.Files.{DocumentUploader, ImageUploader, MimeTypes, RemoteChecks, VideoUploader}

  defmodule PdfOnly do
    def allowed_media_types, do: ["application/pdf"]
    def max_file_size, do: 1_000
  end

  defmodule AudioOnly do
    def allowed_media_types, do: ["audio/wav"]
    def max_file_size, do: 1_000
  end

  defmodule AnyType do
    def allowed_media_types, do: :all
    def max_file_size, do: :all
  end

  defp check(headers, definition, status \\ 200),
    do: RemoteChecks.check_headers(status, headers, definition)

  defp content_type(type), do: [{"content-type", type}]

  defp assert_refused_type(result, code \\ :file_type_not_allowed),
    do: assert({:error, %Bonfire.Fail{code: ^code}} = result)

  describe "Content-Type against the definition's types" do
    test "an allowed type passes (control)" do
      assert :ok = check(content_type("image/png"), ImageUploader)
    end

    test "a type that is not allowed, and not a fallback, is refused" do
      assert_refused_type(check(content_type("application/pdf"), ImageUploader))
    end

    test "header names are compared in lower case" do
      assert :ok = check([{"Content-Type", "image/png"}], ImageUploader)

      assert_refused_type(check([{"CONTENT-TYPE", "application/pdf"}], ImageUploader))
    end

    test "a definition that allows every type passes any type" do
      assert :ok = check(content_type("application/x-whatever"), AnyType)
    end
  end

  describe "fallback Content-Types, which a misconfigured server sends" do
    for type <- [
          "application/octet-stream",
          "binary/octet-stream",
          "application/unknown",
          "text/plain"
        ] do
      test "#{type} is left to the check on the first bytes" do
        assert :sniff = check(content_type(unquote(type)), ImageUploader)
      end
    end

    test "no Content-Type header is left to the check on the first bytes" do
      assert :sniff = check([], ImageUploader)
      assert :sniff = check([{"x-other", "1"}], ImageUploader)
    end

    test "the list is read from config: a type that was a fallback is refused when it is not in a list" do
      assert :sniff = check(content_type("application/octet-stream"), ImageUploader)

      Process.put([:bonfire_files, :remote_fallback_content_types], ["text/plain"])

      assert_refused_type(check(content_type("application/octet-stream"), ImageUploader))
      assert :sniff = check(content_type("text/plain"), ImageUploader)
    end

    test "a type the definition allows passes even when it is a fallback" do
      assert :ok = check(content_type("text/plain"), AnyType)
    end
  end

  describe "content-length" do
    test "over the definition's max size is refused, under it passes" do
      too_big = [
        {"content-type", "image/png"},
        {"content-length", "#{ImageUploader.max_file_size() + 1}"}
      ]

      fits = [
        {"content-type", "image/png"},
        {"content-length", "#{ImageUploader.max_file_size()}"}
      ]

      assert :ok = check(fits, ImageUploader)
      assert {:error, %Bonfire.Fail{code: :file_too_large}} = check(too_big, ImageUploader)
    end

    test "a definition with no size limit has none" do
      assert :ok =
               check([{"content-type", "image/png"}, {"content-length", "999999999999"}], AnyType)
    end

    test "a content-length that is not a number is ignored" do
      assert :ok =
               check([{"content-type", "image/png"}, {"content-length", "lots"}], ImageUploader)
    end
  end

  describe "status" do
    test "a status other than 200 is refused" do
      assert {:error, {:unexpected_status, 404}} =
               check(content_type("image/png"), ImageUploader, 404)

      assert {:error, {:unexpected_status, 206}} =
               check(content_type("image/png"), ImageUploader, 206)

      assert :ok = check(content_type("image/png"), ImageUploader, 200)
    end
  end

  describe "parameters and aliases of the Content-Type" do
    test "parameters and case are ignored" do
      assert :ok = check(content_type("image/png; charset=binary"), ImageUploader)
      assert :ok = check(content_type("IMAGE/PNG"), ImageUploader)
      assert :ok = check(content_type("  Image/Png ;q=1"), ImageUploader)
      assert_refused_type(check(content_type("application/pdf; charset=binary"), ImageUploader))
    end

    for alias_type <- ["image/jpg", "image/pjpeg", "image/x-png"] do
      test "#{alias_type} passes as the type it is an alias of, for the image definition" do
        assert :ok = check(content_type(unquote(alias_type)), ImageUploader)
      end

      test "#{alias_type} is refused by a definition that allows only PDF" do
        assert_refused_type(check(content_type(unquote(alias_type)), PdfOnly))
      end
    end

    for alias_type <- ["audio/x-wav", "audio/wave", "audio/vnd.wave"] do
      test "#{alias_type} passes for a definition that allows audio/wav" do
        assert :ok = check(content_type(unquote(alias_type)), AudioOnly)
      end

      test "#{alias_type} is refused by a definition that allows only PDF" do
        assert_refused_type(check(content_type(unquote(alias_type)), PdfOnly))
      end
    end

    test "normalize_type maps each alias to the type it is an alias of" do
      assert MimeTypes.normalize_type("image/jpg") == "image/jpeg"
      assert MimeTypes.normalize_type("image/pjpeg") == "image/jpeg"
      assert MimeTypes.normalize_type("image/x-png") == "image/png"
      assert MimeTypes.normalize_type("audio/wave") == "audio/wav"
      assert MimeTypes.normalize_type("audio/vnd.wave") == "audio/wav"
      assert MimeTypes.normalize_type("image/png") == "image/png"
    end
  end

  describe "no definition given" do
    test "a type that any one of the definitions allows passes: an image, a video, a document" do
      Process.put([:bonfire_files, :all_allowed_media_types], ["application/pdf", "text/csv"])

      assert :ok = check(content_type("image/png"), nil)
      assert :ok = check(content_type("video/mp4"), nil)
      assert :ok = check(content_type("text/csv"), nil)
    end

    test "a type none of them allows is refused" do
      assert_refused_type(check(content_type("application/x-whatever"), nil))
      assert_refused_type(check(content_type("audio/x-unknown"), nil))
    end

    test "a content-length over the largest max size is refused, one between the smallest and the largest passes" do
      largest =
        Enum.max([
          ImageUploader.max_file_size(),
          DocumentUploader.max_file_size(),
          VideoUploader.max_file_size()
        ])

      smallest =
        Enum.min([
          ImageUploader.max_file_size(),
          DocumentUploader.max_file_size(),
          VideoUploader.max_file_size()
        ])

      between = [{"content-type", "video/mp4"}, {"content-length", "#{smallest + 1}"}]
      at_largest = [{"content-type", "video/mp4"}, {"content-length", "#{largest}"}]
      over = [{"content-type", "video/mp4"}, {"content-length", "#{largest + 1}"}]

      assert :ok = check(between, nil)
      assert :ok = check(at_largest, nil)
      assert {:error, %Bonfire.Fail{code: :file_too_large}} = check(over, nil)
    end

    test "a fallback type goes to the check on the first bytes" do
      assert :sniff = check(content_type("application/octet-stream"), nil)
      assert :sniff = check([], nil)
    end

    test "with a definition given, its own types and size apply, though the union allows more" do
      assert :ok = check(content_type("application/pdf"), PdfOnly)
      assert_refused_type(check(content_type("application/pdf"), ImageUploader))
      assert_refused_type(check(content_type("video/mp4"), ImageUploader))

      over_image = [
        {"content-type", "image/png"},
        {"content-length", "#{ImageUploader.max_file_size() + 1}"}
      ]

      assert {:error, %Bonfire.Fail{code: :file_too_large}} = check(over_image, ImageUploader)
      assert :ok = check(over_image, nil)
    end
  end
end
