# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.Live.RmsFaspTest do
  @moduledoc """
  Live interop: this instance as an RMS client against the reference provider, https://github.com/mastodon/rms_fasp. No mocks: real HTTP, real signatures both ways, and the provider really fetches the ActivityPub object and the image of a real post of this instance, from the test server (`just test-fasp-live` turns it on, `localhost:4000`).

  Excluded by default (tag `:live_fasp`). Run with `just test-fasp-live extensions/bonfire_files/test/live`, which needs:

    * `FASP_LIVE_URL`: where rms_fasp listens, eg. `http://localhost:3000`
    * `RMS_FASP_DIR`: the clone of rms_fasp. Each test removes the provider's servers of this instance's base URL and sets its registration mode, and deletes the ones it registered (by id), through the commands of the clone's untracked `bin/local` (`remove-servers`, `remove-servers-by-id`, `open-registration`)
    * `FASP_LIVE_RUNNER`: a shell command prefix that runs a Ruby snippet in the rms_fasp app, as `$FASP_LIVE_RUNNER '<ruby>'`. Only one test helper uses it, the diagnostic that asks the provider for an object with its own signed fetch (it calls a private method of the provider: a one-off, not a fixed operation)

  rms_fasp has to accept the registration POST without a CSRF token (a local overlay, not stock), and to be able to reach `localhost:4000`.

  There is no SQL sandbox in this mode, so what a test creates stays in the test database: the posts and users are new each time (random), and each test deletes the peers it registered.
  """
  use Bonfire.DataCase, async: false
  @moduletag :live_fasp
  @moduletag :fasp
  # what a test creates is committed, so the test server (and the provider's fetch through it) sees it
  @moduletag db_sandbox: false

  import ExUnit.CaptureLog
  import Ecto.Query

  alias Bonfire.Fasp.Adapter
  alias Bonfire.Fasp.Client
  alias Fasp.Media.Client, as: Media

  @opts [skip_boundary_check: true]
  @poll_timeout :timer.seconds(60)

  setup do
    url = System.fetch_env!("FASP_LIVE_URL")
    %URI{host: host, port: port} = URI.parse(url)
    Process.put(:ssrf_allow_hosts, ["#{host}:#{port}"])

    # only the servers of this instance's client base URL, and their stored media: a dev instance registered at the same provider under another base URL keeps its server
    reset_provider!()

    # the provider forgot our servers above, so a peer of ours left from an earlier run (it is signed for a registration that no longer exists) would only be answered with 401
    for row <- Bonfire.Fasp.repo().all(Bonfire.Fasp.Client.PeerProvider),
        String.starts_with?(to_string(Bonfire.Fasp.Peer.base_url(row)), url),
        do: Bonfire.Fasp.repo().delete(row)

    Bonfire.Common.Cache.remove_group(:lists)

    # no sandbox: delete the peers this test registers, so the next run starts without them
    {:ok, ids} = Agent.start(fn -> [] end)

    on_exit(fn ->
      registered = Agent.get(ids, & &1)
      Agent.stop(ids)
      local_ids = Enum.map(registered, &elem(&1, 0))

      Bonfire.Fasp.repo().delete_all(
        from(p in Bonfire.Fasp.Client.PeerProvider, where: p.id in ^local_ids)
      )

      # by the id the provider gave each of them, as the base URL may be shared
      if registered != [],
        do: provider!("remove-servers-by-id", Enum.map(registered, &elem(&1, 1)))

      Bonfire.Common.Cache.remove_group(:lists)
    end)

    {:ok, url: url, ids: ids}
  end

  # a fixed operation on the provider: a command of the untracked `bin/local` of the rms_fasp clone (`RMS_FASP_DIR`), see its header
  defp provider!(command, args) do
    bin = Path.join(System.fetch_env!("RMS_FASP_DIR"), "bin/local")
    assert {_, 0} = System.cmd(bin, [command | args], stderr_to_stdout: true)
  end

  defp reset_provider!() do
    provider!("remove-servers", [Adapter.base_url(:client)])
    provider!("open-registration", [])
  end

  defp registered_peer!(url, ids) do
    assert {:ok, %{__struct__: Fasp.Peer, state: :registered, role: :client} = peer} =
             Client.add_provider(url, @opts)

    Agent.update(ids, &[{peer.local_id, peer.remote_id} | &1])
    Adapter.get_peer_by_local_id(peer.local_id, :client)
  end

  defp activated_peer!(url, ids) do
    # the one function the dev setup calls too
    assert {:ok,
            %{__struct__: Fasp.Peer, state: :registered, capabilities: [%{"id" => "rms"}]} = peer} =
             Client.add_provider_with_capability(url, "rms", @opts)

    Agent.update(ids, &[{peer.local_id, peer.remote_id} | &1])
    Adapter.get_peer_by_local_id(peer.local_id, :client)
  end

  # a real post, by a new user, with an uploaded image (as `Bonfire.Social.Fake.post_with_media/3` does, with the boundary given). Returns the AP object's id, and the URL of the image that the object carries (the provider only stores a file whose URL is in the object it fetches, so a store that ends `:ok` shows they are the same)
  defp post_with_image!(boundary) do
    me = fake_user!()
    media = Bonfire.Social.Fake.upload_media(:images, me, "rms live")

    assert {:ok, post} =
             Bonfire.Posts.publish(
               current_user: me,
               post_attrs: %{
                 post_content: %{html_body: "rms_fasp live test #{Ecto.UUID.generate()}"},
                 uploaded_media: [media]
               },
               boundary: boundary
             )

    {Bonfire.Common.URIs.maybe_generate_canonical_url(post), Bonfire.Files.inline_url(media)}
  end

  # the status and start of the body that this instance answers to the provider's own signed request for an object (its first one: `FaspBase::ActivityPubObject#message_signature_request`), to show why a fetch fails
  defp provider_get_object(object_id) do
    ruby =
      ~s|begin; r = FaspBase::ActivityPubObject.new(uri: "#{object_id}").send(:message_signature_request); puts "STATUS #{"\#{r.status}"} #{"\#{r.body.to_s[0, 300]}"}"; rescue => e; puts "ERROR #{"\#{e.class}"} #{"\#{e.message[0, 300]}"}"; end|

    {output, _} =
      System.cmd("bash", ["-c", "#{System.fetch_env!("FASP_LIVE_RUNNER")} '#{ruby}'"],
        stderr_to_stdout: true
      )

    output
    |> String.split("\n")
    |> Enum.filter(&String.starts_with?(&1, ["STATUS", "ERROR"]))
    |> Enum.join(" ")
  end

  defp store!(peer, object_id, url) do
    assert {:ok, [%{url: ^url, id: id}]} = Media.store(peer, object_id, [url])
    assert is_binary(id)
    id
  end

  # polls until the provider has finished with a media (`:ok` or `:rejected`), or the timeout
  defp wait_for_media!(peer, id, deadline \\ System.monotonic_time(:millisecond) + @poll_timeout) do
    assert {:ok, %{status: status} = media} = Media.media(peer, id)

    cond do
      status in [:ok, :rejected] ->
        media

      System.monotonic_time(:millisecond) > deadline ->
        flunk("media #{id} still #{inspect(status)} after #{@poll_timeout} ms: #{inspect(media)}")

      true ->
        Process.sleep(1_000)
        wait_for_media!(peer, id, deadline)
    end
  end

  test "open registration stores the peer, and the provider offers rms", %{url: url, ids: ids} do
    peer = registered_peer!(url, ids)

    assert peer.remote_id != ""
    assert peer.base_url == url <> "/fasp"

    assert {:ok, offered} = Client.offered_capabilities(peer.local_id, @opts)
    assert %{"id" => "rms"} = Enum.find(offered, &(&1["id"] == "rms"))
  end

  # rms_fasp answers an already registered base URL with a Rails error page, not a problem document (see `Fasp.Client.Registration.register/2`)
  test "registering the same base URL twice shows the provider's reason", %{url: url, ids: ids} do
    _peer = registered_peer!(url, ids)

    assert {:error, {:invalid, [%{"detail" => detail}]} = reason} =
             Client.add_provider(url, @opts)

    assert detail =~ "Base url has already been taken"

    assert Bonfire.Fasp.Client.Web.Messages.error(reason) =~ "Base url has already been taken"
  end

  test "enabling rms makes the provider one that stores", %{url: url, ids: ids} do
    peer = activated_peer!(url, ids)

    assert peer.local_id in Enum.map(Client.peers_with_capability("rms"), & &1.id)
  end

  test "registering and enabling again reuses the peer, and an unknown capability is refused",
       %{url: url, ids: ids} do
    peer = activated_peer!(url, ids)

    assert {:ok, %{__struct__: Fasp.Peer, local_id: local_id}} =
             Client.add_provider_with_capability(url, "rms", @opts)

    assert local_id == peer.local_id

    assert {:error, :unknown_capability} =
             Client.add_provider_with_capability(url, "no_such_capability", @opts)

    assert {:ok, peers} = Client.list_peers(@opts)
    assert [^local_id] = peers |> Enum.map(& &1.id) |> Enum.filter(&(&1 == local_id))
  end

  test "features: the content types and the image representation, with the older key's warning",
       %{url: url, ids: ids} do
    peer = activated_peer!(url, ids)

    log =
      capture_log(fn ->
        send(self(), {:features, Media.features(peer)})
      end)

    assert_received {:features, {:ok, features}}

    assert "image/png" in features.content_types
    assert %{type: "image"} in features.representations
    assert is_list(features.content_security_policy_hosts)

    # rms_fasp still sends the older draft's `mediaType` for the representation (Q16 b)
    assert log =~ ~s(older key "mediaType")
    assert log =~ url
  end

  test "namespace", %{url: url, ids: ids} do
    peer = activated_peer!(url, ids)

    assert {:ok, namespace} = Media.namespace(peer)
    assert namespace != ""
  end

  test "a batch store of a public post's image ends as ok, with the file's details",
       %{url: url, ids: ids} do
    peer = activated_peer!(url, ids)
    {object_id, image} = post_with_image!("public")

    log =
      capture_log(fn ->
        id = store!(peer, object_id, image)
        send(self(), {:media, id, wait_for_media!(peer, id)})
      end)

    assert_received {:media, id, media}
    IO.inspect(media, label: "rms_fasp media")

    if media.status == :rejected,
      do:
        flunk(
          "the provider rejected a public post: #{inspect(media)}\nwhat the provider's own signed GET of the object gets: #{provider_get_object(object_id)}"
        )

    assert %{status: :ok, activitypub_id: ^object_id, original_url: ^image} = media
    assert media.id == id
    assert is_binary(media.content_type)
    assert media.content_length > 0
    assert is_binary(media.content_digest)

    # the provider's older keys of Q16 b
    # rms_fasp with webhooks (#34) sends `activityPubId`, before it `activityPub.id`
    assert log =~ ~s(older key "activityPubId")
    assert log =~ ~s(older key "originalURL")
    # rms_fasp sends the id as a JSON number, the client reads it as a string (Q454 a)
    assert log =~ "integer"
  end

  # rms_fasp's public URL of a stored media. This is its current, older-draft path (`<fasp base>/rms/<namespace>/<id>.<ext>?sig=...`, with the signature as a query parameter); the spec's differs (`/rms/v0/p/:namespace/:id/:sig.:ext`, https://github.com/mastodon/rms_fasp/issues/41).
  # TODO: remove this commented builder of main's path once nothing needs it for comparison: the client's `Fasp.Media.PublicUrl.build/4` (the path of rms_fasp #22) replaced it
  # defp public_media_url(peer, provider_url, namespace, media_id, ext, opts \\ []) do
  #   unsigned = "#{String.trim_trailing(provider_url, "/")}/fasp/rms/#{namespace}/#{media_id}.#{ext}"
  #   digest = :crypto.hash(:sha256, unsigned) |> Base.encode64()
  #   sig = :public_key.sign(digest, :none, peer.private_key) |> Base.encode64()
  #   sig = if opts[:tamper], do: String.reverse(sig), else: sig
  #
  #   unsigned <> "?sig=" <> URI.encode_www_form(sig)
  # end

  # the client's builder; `tamper: true` changes the signature's first character, so it is still valid Base64 but not ours (a reversed one is not Base64 and the provider answers 500, not 404)
  defp public_media_url(peer, namespace, media_id, ext, opts \\ []) do
    url = Fasp.Media.PublicUrl.build(peer, namespace, media_id, ext)

    if opts[:tamper],
      do:
        Regex.replace(~r{(/p/[^/]+/[^/]+/)([^/.]+)}, url, fn _, prefix, sig ->
          <<first::binary-size(1), rest::binary>> = sig
          prefix <> if(first == "A", do: "B", else: "A") <> rest
        end),
      else: url
  end

  test "a stored media loads through imgproxy as png and as webp, and a tampered signature is refused",
       %{url: url, ids: ids} do
    peer = activated_peer!(url, ids)
    {object_id, image} = post_with_image!("public")
    id = store!(peer, object_id, image)
    media = wait_for_media!(peer, id)
    assert %{status: :ok} = media
    assert {:ok, namespace} = Media.namespace(peer)

    # no redirect followed here: the provider answers 302 to imgproxy
    png_url = public_media_url(peer, namespace, id, "png")
    assert %{status: 302} = redirected = Req.get!(png_url, redirect: false, retry: false)
    [location] = Req.Response.get_header(redirected, "location")
    assert %URI{host: imgproxy_host, port: imgproxy_port} = URI.parse(location)
    assert {imgproxy_host, imgproxy_port} != {URI.parse(url).host, URI.parse(url).port}

    # imgproxy serves the image, as png
    assert %{status: 200, body: png} =
             png_response = Req.get!(location, decode_body: false, retry: false)

    assert ["image/png" <> _] = Req.Response.get_header(png_response, "content-type")

    # the output format is the extension
    webp_url = public_media_url(peer, namespace, id, "webp")
    assert %{status: 302} = webp_redirect = Req.get!(webp_url, redirect: false, retry: false)
    [webp_location] = Req.Response.get_header(webp_redirect, "location")

    assert %{status: 200, body: webp} =
             webp_response = Req.get!(webp_location, decode_body: false, retry: false)

    assert ["image/webp" <> _] = Req.Response.get_header(webp_response, "content-type")

    # control: a signature that is not ours is refused
    assert %{status: 404} =
             Req.get!(public_media_url(peer, namespace, id, "png", tamper: true),
               redirect: false,
               retry: false
             )

    # imgproxy re-encodes the image, so its bytes differ from the stored file's (`content_length`): the decoded image is what compares, 150x150 for the fixture upload
    for body <- [png, webp] do
      assert {:ok, image} = Image.from_binary(body)
      assert {150, 150} = {Image.width(image), Image.height(image)}
    end
  end

  # What ingest does for a remote post's attachment, against the real provider: a link row to the image (made as an incoming attachment is), given to `RemoteMedia.queue/2` with the public post's AP id. The provider has to fetch the object and the image from this instance, so they are those of a real local post: a remote post's could not be fetched. This test server runs Oban inline (`FEDERATE=yes`), so the store job runs as it is enqueued.
  test "a public post's image link is stored by the provider through the store job, and the hold ends ok at the provider",
       %{url: url, ids: ids} do
    alias Bonfire.Files.{Hold, RemoteMedia, RemoteMediaPresets}

    peer = activated_peer!(url, ids)
    {object_id, image} = post_with_image!("public")

    Bonfire.Common.Config.put([RemoteMediaPresets, :values], %{public_image: :fasp_cache})

    on_exit(fn ->
      Bonfire.Common.Config.put([RemoteMediaPresets, :values], %{})
      Bonfire.Common.Cache.remove_group(:lists)
    end)

    # the row `save_url_as_media/4` makes (see `Bonfire.Files.upload_or_add_url/5`); that function would find the local post's own stored row for this URL (it is a local upload's), so the link row is made as it does, by `Media.insert/4`
    me = fake_user!()

    assert {:ok, row} =
             Bonfire.Files.Media.insert(
               me,
               image,
               %{size: 0, media_type: "image/png"},
               %{media_type: "image/png", client_name: "rms live", url: image}
             )

    assert RemoteMedia.needs_file?(row)
    assert [_job] = RemoteMedia.queue([row], scope: :public, ap_id: object_id)

    assert [%Hold{} = hold] =
             Bonfire.Common.Config.repo().all(from(h in Hold, where: h.id == ^row.id))

    assert hold.peer_id == peer.local_id
    assert hold.status == :enqueued
    assert is_binary(hold.request_id)

    # the row is not filled here: the provider stores the file
    assert {:ok, %{file: nil}} = Bonfire.Files.Media.one(id: row.id)

    assert %{status: :ok, content_type: "image/png", original_url: ^image} =
             wait_for_media!(peer, hold.request_id)

    # the row's `/files/redir` URL on the test server: the on-demand check finds the hold ok and redirects to the provider's signed URL
    Bonfire.Common.Config.put([:bonfire_files, :redir_storages], %{"remote" => :lookup})
    on_exit(fn -> Bonfire.Common.Config.put([:bonfire_files, :redir_storages], %{}) end)

    redir =
      "#{Bonfire.Common.URIs.base_url()}/files/redir/remote/data/uploads/#{me.id}/images/#{row.id}.png"

    assert %{status: 302} = redirected = Req.get!(redir, redirect: false, retry: false)
    [location] = Req.Response.get_header(redirected, "location")
    assert {:ok, namespace} = Media.namespace(peer)
    assert location == public_media_url(peer, namespace, hold.request_id, "png")

    assert %Hold{status: :ok, request_id: request_id} =
             Bonfire.Common.Config.repo().get_by(Hold, id: row.id, peer_id: hold.peer_id)

    locator_id = "#{hold.peer_id}/#{request_id}"

    assert {:ok, %{file: %Entrepot.Locator{id: ^locator_id}}} =
             Bonfire.Files.Media.one(id: row.id)

    # the provider's URL loads: 302 to imgproxy, which serves the image (the fixture upload is 150 wide, so no size is asked for)
    assert %{status: 302} = provider_redirect = Req.get!(location, redirect: false, retry: false)
    [imgproxy] = Req.Response.get_header(provider_redirect, "location")
    assert %{status: 200} = served = Req.get!(imgproxy, decode_body: false, retry: false)
    assert ["image/png" <> _] = Req.Response.get_header(served, "content-type")

    # control: a signature that is not ours is refused
    assert %{status: 404} =
             Req.get!(public_media_url(peer, namespace, hold.request_id, "png", tamper: true),
               redirect: false,
               retry: false
             )
  end

  # a link row to `image`, queued for the provider as ingest does, with the AP id of its post. Returns the row's `:enqueued` hold (the test server runs Oban inline, so the store job has run). `public_image` goes to the provider by the presets, so the row is `:fasp_cache`
  defp queued_hold!(object_id, image) do
    alias Bonfire.Files.{Hold, RemoteMedia, RemoteMediaPresets}

    Bonfire.Common.Config.put([RemoteMediaPresets, :values], %{public_image: :fasp_cache})

    on_exit(fn ->
      Bonfire.Common.Config.put([RemoteMediaPresets, :values], %{})
      Bonfire.Common.Cache.remove_group(:lists)
    end)

    assert {:ok, row} =
             Bonfire.Files.Media.insert(
               fake_user!(),
               image,
               %{size: 0, media_type: "image/png"},
               %{media_type: "image/png", client_name: "rms live", url: image}
             )

    assert [_job] = RemoteMedia.queue([row], scope: :public, ap_id: object_id)

    assert [%Hold{status: :enqueued} = hold] =
             Bonfire.Common.Config.repo().all(from(h in Hold, where: h.id == ^row.id))

    hold
  end

  # polls the stored hold (not the provider, and no `check_hold/1`) until it is no longer `:enqueued`: only a webhook of the provider changes it
  defp wait_for_hold!(hold, deadline \\ System.monotonic_time(:millisecond) + @poll_timeout) do
    current =
      Bonfire.Common.Config.repo().get_by(Bonfire.Files.Hold, id: hold.id, peer_id: hold.peer_id)

    cond do
      current.status != :enqueued ->
        current

      System.monotonic_time(:millisecond) > deadline ->
        flunk(
          "hold #{hold.request_id} still enqueued after #{@poll_timeout} ms: no webhook arrived"
        )

      true ->
        Process.sleep(500)
        wait_for_hold!(hold, deadline)
    end
  end

  # needs rms_fasp with its webhooks (https://github.com/mastodon/rms_fasp/pull/34) merged onto its image representations (#22): it posts the hook to `<our base URL>/fasp/rms/v0/hooks/...`, and its `create` hook goes to the `reject` path
  test "a stored image's hold becomes ok by the provider's webhook, with no check of the hold",
       %{url: url, ids: ids} do
    peer = activated_peer!(url, ids)
    {object_id, image} = post_with_image!("public")
    hold = queued_hold!(object_id, image)
    assert hold.peer_id == peer.local_id

    assert %{status: :ok, reason_code: nil} = wait_for_hold!(hold)

    # the hook also gave the row its file, as the check does
    locator_id = "#{hold.peer_id}/#{hold.request_id}"

    assert {:ok, %{file: %Entrepot.Locator{id: ^locator_id}}} =
             Bonfire.Files.Media.one(id: hold.id)
  end

  # the reason code is the provider's own for that media (what it says to `GET media/:id`): for a post that is not public rms_fasp says `unreachable` (it can't fetch the object), not `private`
  test "the hold of a post that is not public becomes rejected, with the provider's reason code, by its webhook",
       %{url: url, ids: ids} do
    peer = activated_peer!(url, ids)
    {object_id, image} = post_with_image!("mentions")
    hold = queued_hold!(object_id, image)

    assert %{status: :rejected, reason_code: code} = wait_for_hold!(hold)
    assert is_binary(code)
    assert %{status: :rejected, reason: %{code: ^code}} = wait_for_media!(peer, hold.request_id)
  end

  test "media of a post that is not public is rejected", %{url: url, ids: ids} do
    peer = activated_peer!(url, ids)
    {object_id, image} = post_with_image!("mentions")

    id = store!(peer, object_id, image)

    assert %{status: :rejected, reason: reason} = wait_for_media!(peer, id)
    IO.inspect(reason, label: "rms_fasp rejection of a non-public post")
  end

  test "a stored media is deleted, with a reason", %{url: url, ids: ids} do
    peer = activated_peer!(url, ids)
    {object_id, image} = post_with_image!("public")

    id = store!(peer, object_id, image)
    assert %{status: :ok} = wait_for_media!(peer, id)

    assert :ok = Media.delete(peer, id, :deleted, "the post was deleted")

    # rms_fasp ignores the reason header; what it answers afterwards is recorded, not asserted on
    IO.inspect(Media.media(peer, id), label: "rms_fasp media after delete")
  end
end
