# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.Live.RmsFaspTest do
  @moduledoc """
  Live interop: this instance as an RMS client against the reference provider, https://github.com/mastodon/rms_fasp. No mocks: real HTTP, real signatures both ways, and the provider really fetches the ActivityPub object and the image of a real post of this instance, from the test server (`just test-fasp-live` turns it on, `localhost:4000`).

  Excluded by default (tag `:live_fasp`). Run with `just test-fasp-live extensions/bonfire_files/test/live`, which needs:

    * `FASP_LIVE_URL`: where rms_fasp listens, eg. `http://localhost:3000`
    * `FASP_LIVE_RUNNER`: a shell command prefix that runs a Ruby snippet in the rms_fasp app, as `$FASP_LIVE_RUNNER '<ruby>'`, eg. `bin/rails runner` of a host-run rms_fasp. Each test uses it to remove the provider's servers of this instance's base URL (and delete the ones it registered, by id), and to set its registration mode.

  rms_fasp has to accept the registration POST without a CSRF token (a local overlay, not stock), and to be able to reach `localhost:4000`.

  There is no SQL sandbox in this mode, so what a test creates stays in the test database: the posts and users are new each time (random), and each test deletes the peers it registered.
  """
  use Bonfire.DataCase, async: false
  @moduletag :live_fasp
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
    runner = System.fetch_env!("FASP_LIVE_RUNNER")

    %URI{host: host, port: port} = URI.parse(url)
    Process.put(:ssrf_allow_hosts, ["#{host}:#{port}"])

    # only the servers of this instance's client base URL, and their stored media: a dev instance registered at the same provider under another base URL keeps its server
    reset_provider!(runner)

    # the provider forgot our servers above, so a peer of ours left from an earlier run (it is signed for a registration that no longer exists) would only be answered with 401
    Bonfire.Fasp.repo().delete_all(
      from(p in Bonfire.Fasp.Peer, where: like(p.base_url, ^"#{url}%"))
    )

    Bonfire.Common.Cache.remove_group(:lists)

    # no sandbox: delete the peers this test registers, so the next run starts without them
    {:ok, ids} = Agent.start(fn -> [] end)

    on_exit(fn ->
      registered = Agent.get(ids, & &1)
      Agent.stop(ids)
      local_ids = Enum.map(registered, &elem(&1, 0))

      Bonfire.Fasp.repo().delete_all(
        from(p in Bonfire.Fasp.Peer, where: p.local_id in ^local_ids)
      )

      # by the id the provider gave each of them, as the base URL may be shared
      forget_provider_servers!(
        runner,
        "id: [#{registered |> Enum.map(&elem(&1, 1)) |> Enum.join(", ")}]"
      )

      Bonfire.Common.Cache.remove_group(:lists)
    end)

    {:ok, url: url, ids: ids}
  end

  # the provider's servers that match `conditions` (the Ruby arguments of `FaspBase::Server.where`), with the storage requests that reference them
  defp forget_provider_servers!(runner, conditions) do
    ruby =
      ~s|scope = FaspBase::Server.where(#{conditions}); StorageRequest.where(fasp_base_server_id: scope.select(:id)).destroy_all; scope.destroy_all|

    assert {_, 0} = System.cmd("bash", ["-c", "#{runner} '#{ruby}'"], stderr_to_stdout: true)
  end

  defp reset_provider!(runner) do
    forget_provider_servers!(runner, ~s|base_url: "#{Adapter.base_url(:client)}"|)

    ruby =
      ~s|FaspBase::Setting.find_or_initialize_by(name: "registration").update!(value: "automatic")|

    assert {_, 0} = System.cmd("bash", ["-c", "#{runner} '#{ruby}'"], stderr_to_stdout: true)
  end

  defp registered_peer!(url, ids) do
    assert {:ok, %Fasp.Peer{state: :registered, role: :client} = peer} =
             Client.add_provider(url, @opts)

    Agent.update(ids, &[{peer.local_id, peer.remote_id} | &1])
    Adapter.get_peer_by_local_id(peer.local_id)
  end

  defp activated_peer!(url, ids) do
    # the one function the dev setup calls too
    assert {:ok, %Fasp.Peer{state: :registered, capabilities: [%{"id" => "rms"}]} = peer} =
             Client.add_provider_with_capability(url, "rms", @opts)

    Agent.update(ids, &[{peer.local_id, peer.remote_id} | &1])
    Adapter.get_peer_by_local_id(peer.local_id)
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

    assert peer.local_id in Enum.map(Client.peers_with_capability("rms"), & &1.local_id)
  end

  test "registering and enabling again reuses the peer, and an unknown capability is refused",
       %{url: url, ids: ids} do
    peer = activated_peer!(url, ids)

    assert {:ok, %Fasp.Peer{local_id: local_id}} =
             Client.add_provider_with_capability(url, "rms", @opts)

    assert local_id == peer.local_id

    assert {:error, :unknown_capability} =
             Client.add_provider_with_capability(url, "no_such_capability", @opts)

    assert {:ok, peers} = Client.list_peers(@opts)
    assert [^local_id] = peers |> Enum.map(& &1.local_id) |> Enum.filter(&(&1 == local_id))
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
    assert log =~ ~s(older key "activityPub.id")
    assert log =~ ~s(older key "originalURL")
    # rms_fasp sends the id as a JSON number, the client reads it as a string (Q454 a)
    assert log =~ "integer"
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
