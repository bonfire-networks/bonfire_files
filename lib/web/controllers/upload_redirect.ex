defmodule Bonfire.Files.Web.UploadRedirectController do
  use Bonfire.UI.Common.Web, :controller

  @doc """
  Besides the redirect, `call(conn, :placeholder)` is the preview of the "being prepared" image at `/files/placeholder/preparing`: the same image `respond(:preparing, ...)` answers, chosen by `Accept`, or by `?format=svg|webp|png`. Public (the image holds no data); status 200 and no `Retry-After`, as nothing is being waited for.
  """
  def call(conn, :placeholder) do
    conn = Plug.Conn.fetch_query_params(conn)
    send_placeholder(conn, 200, placeholder_format(conn, conn.query_params["format"]))
  end

  def call(
        %{params: %{"creator" => creator, "type" => type, "path" => path} = params} = conn,
        _params
      ) do
    "/data/uploads/#{creator}/#{type}/#{path}"
    |> maybe_redirect_url(params["storage"])
    |> respond(conn, fn ->
      if target = params["target"] do
        info(
          from_ok(Base.url_decode64(target)) || target,
          "Redirecting to #{type} URL for #{path} by #{creator} in storage #{params["storage"]} for target"
        )
      end
    end)
  end

  # the path is empty for a link that names a storage but no file
  def call(%{params: %{"path" => path} = params} = conn, _params) when path != [] do
    path
    |> maybe_redirect_url(params["storage"])
    |> respond(conn, fn ->
      if target = params["target"] do
        info(
          from_ok(Base.url_decode64(target)) || target,
          "Redirecting to upload URL for #{path} in storage #{params["storage"]} for target"
        )
      end
    end)
  end

  def call(conn, _params) do
    Plug.Conn.send_resp(conn, 404, l("Not Found"))
  end

  # a URL: redirect. `{:temporary, url}`: redirect, for now only (a media provider is not serving the media yet, or its URL can't be built), so a client may keep it only for a short time. `:preparing`: a placeholder image instead, as the provider is still preparing the media. Anything else: no URL
  defp respond(url, conn, log) when is_binary(url) do
    log.()

    conn
    |> redirect_to(url, type: :maybe_external)
  end

  defp respond({:temporary, url}, conn, log) when is_binary(url) do
    log.()

    conn
    |> Plug.Conn.put_resp_header("cache-control", "public, max-age=#{max_age()}")
    |> redirect_to(url, type: :maybe_external)
  end

  defp respond(:preparing, conn, _log) do
    # 202, not 503: an `<img>` shows an image only for a success status. The body is the image; `Retry-After` is for clients that read it
    conn
    |> Plug.Conn.put_resp_header(
      "retry-after",
      to_string(Bonfire.Files.placeholder_retry_after())
    )
    |> send_placeholder(202, placeholder_format(conn, nil))
  end

  defp respond(e, conn, _log) do
    error(e, "Could not generate URL for upload")

    Plug.Conn.send_resp(conn, 404, "Could not generate URL for upload")
  end

  defp max_age, do: div(Bonfire.Files.url_cache_ttl_enqueued(), 1000)

  # the format asked for (`svg` or `webp`), else by `Accept`: the SVG when the client takes SVG, else the WebP rendered from it, whatever else `Accept` says (`Bonfire.Files.Placeholder`)
  defp placeholder_format(_conn, format) when format in ["svg", "webp"],
    do: String.to_existing_atom(format)

  defp placeholder_format(conn, _) do
    accept = conn |> Plug.Conn.get_req_header("accept") |> Enum.join(",")

    if accept =~ "image/svg+xml", do: :svg, else: :webp
  end

  # `Vary: Accept`, as the image depends on it; a short cache
  defp send_placeholder(conn, status, format) do
    conn =
      conn
      |> Plug.Conn.put_resp_header("vary", "accept")
      |> Plug.Conn.put_resp_header("cache-control", "public, max-age=#{max_age()}")

    case format do
      :svg ->
        conn
        |> Plug.Conn.put_resp_content_type("image/svg+xml")
        |> Plug.Conn.send_resp(status, Bonfire.Files.Placeholder.svg())

      # the file is a static image of the app: redirect to it rather than read it here
      :webp ->
        redirect_to(conn, Bonfire.Files.Placeholder.webp_url(), type: :maybe_external)
    end
  end

  def maybe_redirect_url(path, storage) when is_list(path) do
    Path.join(path)
    |> maybe_redirect_url(storage)
  end

  # no permission check: a file's URL only reaches someone through a page or delivery that checked its object, and most media have no boundary of their own
  def maybe_redirect_url(path, storage) do
    Bonfire.Files.redir_url(path, storage)
  end
end
