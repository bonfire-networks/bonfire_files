# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.URLPreviewCharsetTest do
  @moduledoc """
  A link preview of a page that isn't UTF-8 is stored as UTF-8: the preview's metadata is a jsonb column, which refuses other bytes, so the preview would be lost.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend
  import Tesla.Mock

  alias Bonfire.Files.Media

  # in Latin-1: 0xE8 is "è", 0xE0 is "à"; 0x92 is the Windows-1252 apostrophe, which pages declared as Latin-1 often contain
  @title <<"Perch", 0xE8, " l", 0x92, "citt", 0xE0>>
  @description <<"La citt", 0xE0, " ", 0xE8, " cambiata">>

  defp page(head) do
    <<"<html><head>", head::binary, "<title>", @title::binary,
      "</title><meta property=\"og:description\" content=\"", @description::binary,
      "\"></head><body>ciao</body></html>">>
  end

  defp serve(content_type, body) do
    mock_global(fn
      %{method: :get, url: "https://example.com/" <> _} ->
        %Tesla.Env{status: 200, headers: [{"content-type", content_type}], body: body}

      _ ->
        %Tesla.Env{status: 404, body: ""}
    end)
  end

  defp preview!(url) do
    assert [%Media{id: id}] = Media.maybe_fetch_and_save(fake_user!(), [url]),
           "expected a preview to be saved"

    {:ok, media} = Media.one(id: id)
    media
  end

  test "a page declared as Latin-1 in its Content-Type is stored as UTF-8" do
    serve("text/html; charset=iso-8859-1", page(""))

    media = preview!("https://example.com/latin1-header")

    assert Media.media_label(media) == "Perchè l’città"
    assert Media.description(media) == "La città è cambiata"
  end

  test "a page declared as Latin-1 in a meta tag is stored as UTF-8" do
    serve("text/html", page(~s(<meta charset="ISO-8859-1">)))

    media = preview!("https://example.com/latin1-meta")

    assert Media.media_label(media) == "Perchè l’città"
    assert Media.description(media) == "La città è cambiata"
  end

  # the same page in UTF-16, which a fetch gets as bytes that are mostly invalid UTF-8, or (for ASCII text) valid UTF-8 with a NUL after each character
  defp utf16_page(endian, head) do
    :unicode.characters_to_binary(
      "<html><head>#{head}<title>Perchè l’città</title><meta property=\"og:description\" content=\"La città è cambiata\"></head><body>ciao</body></html>",
      :utf8,
      {:utf16, endian}
    )
  end

  test "a UTF-16 page that starts with a byte order mark is stored as UTF-8, with no declared charset" do
    serve("text/html", <<0xFF, 0xFE>> <> utf16_page(:little, ""))

    media = preview!("https://example.com/utf16-bom")

    assert Media.media_label(media) == "Perchè l’città"
    assert Media.description(media) == "La città è cambiata"
  end

  test "a page declared as UTF-16 in its Content-Type, with no byte order mark, is stored as UTF-8" do
    serve("text/html; charset=utf-16be", utf16_page(:big, ""))

    media = preview!("https://example.com/utf16-header")

    assert Media.media_label(media) == "Perchè l’città"
    assert Media.description(media) == "La città è cambiata"
  end

  test "a page with no declared charset and invalid UTF-8 is stored with the invalid bytes replaced" do
    serve("text/html", page(""))

    media = preview!("https://example.com/undeclared")

    assert Media.media_label(media) == "Perch� l�citt�"
    assert Media.description(media) == "La citt� � cambiata"
  end
end
