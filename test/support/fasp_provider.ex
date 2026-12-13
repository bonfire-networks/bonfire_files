# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.TestFaspProvider do
  @moduledoc """
  A pretend media provider (a FASP with `rms`) for tests, mocked at HTTP only (`Tesla.Mock`, answers signed as the real provider signs them): a registered peer that takes PNGs, accepts a batch, and answers `GET media/<id>` and `GET namespace` as the test says. Every `media/<id>` and `namespace` request is sent to the test process as `{:media_request, id}` and `:namespace_request`.
  """
  import ExUnit.Assertions
  import Ecto.Query, only: [from: 2]

  alias Bonfire.Files
  alias Bonfire.Files.{Hold, ImageUploader, RemoteMedia, RemoteMediaWorker}

  @base "https://fasp.example.com/fasp"
  @ap_id "https://mocked.local/pub/1234"

  def base, do: @base

  @doc "Registers the pretend provider (the peer is its stored `Fasp.Peer`; `peer.local_id` is the AP Peer's id) and lets the test reach its host. Returns `%{peer: peer, key: key}`, the provider's own signing key being `key`."
  def register!(base \\ @base) do
    # fasp_ex and bonfire_fasp are optional: no struct literal nor alias of theirs here, so this compiles without them
    keys = Fasp.Keys
    key = keys.generate()

    {:ok, peer} =
      Bonfire.Fasp.Adapter.insert_peer(
        struct(Fasp.Peer, %{
          role: :client,
          base_url: base,
          local_id: keys.generate_id(),
          remote_id: "our-id-at-the-fasp",
          private_key: keys.generate(),
          remote_public_key: {:ed_pub, :ed25519, elem(key, 2)},
          capabilities: [%{"id" => "rms", "version" => "0.1"}],
          state: :registered
        })
      )

    host = "#{URI.parse(base).host}:443"
    Process.put(:ssrf_allow_hosts, Enum.uniq([host | Process.get(:ssrf_allow_hosts, [])]))
    %{peer: peer, key: key, base: base}
  end

  def signed(status, body, key, peer) do
    body = Jason.encode!(body)
    digest = HTTPSignatures.ContentDigest.build(body)
    {sig_input, sig} = Fasp.Signature.sign_response(key, peer.remote_id, status, digest)

    %Tesla.Env{
      status: status,
      body: body,
      headers: [
        {"content-type", "application/json"},
        {"content-digest", digest},
        {"signature-input", sig_input},
        {"signature", sig}
      ]
    }
  end

  @doc """
  Mocks the provider. Options:
  - `:media`, the answer to `GET media/<id>`: a map (signed, 200, the id added), `{:status, n}` (signed) or `:unsigned`; default `enqueued`
  - `:namespace`, the answer to `GET namespace`: a string, or `:error` (a signed 500); default `"ns1"`
  """
  def mock!(ctx_or_ctxs, opts \\ []) do
    test = self()
    ctxs = List.wrap(ctx_or_ctxs)

    # each provider answers the URLs under its own base
    Tesla.Mock.mock(fn env ->
      Enum.find_value(ctxs, fn %{base: base} = ctx ->
        if String.starts_with?(env.url, base <> "/"),
          do: reply(%{env | url: String.replace_prefix(env.url, base, "")}, ctx, test, opts)
      end)
    end)
  end

  defp reply(env, %{key: key, peer: peer, base: base}, test, opts) do
    answer = Keyword.get(opts, :media, %{"status" => "enqueued"})
    namespace = Keyword.get(opts, :namespace, "ns1")

    case env do
      %{method: :get, url: "/rms/v0/features"} ->
        signed(200, %{"contentTypes" => ["image/png"]}, key, peer)

      %{method: :get, url: "/rms/v0/namespace"} ->
        send(test, :namespace_request)

        case namespace do
          :error -> signed(500, %{}, key, peer)
          ns -> signed(200, %{"namespace" => ns}, key, peer)
        end

      %{method: :post, url: "/rms/v0/media/batch", body: sent} ->
        urls = Jason.decode!(sent)["urls"]

        media =
          urls
          # unique, as the URL caches are by id
          |> Enum.map(fn u ->
            %{"url" => u, "id" => "prov-#{System.unique_integer([:positive])}"}
          end)

        signed(202, %{"media" => media}, key, peer)

      %{method: :get, url: "/rms/v0/p/" <> _ = url} ->
        send(test, {:file_request, base <> url})

        %Tesla.Env{
          status: 200,
          body: "the file's bytes",
          headers: [{"content-type", "image/png"}]
        }

      %{method: :get, url: "/rms/v0/media/" <> id} ->
        send(test, {:media_request, id})

        case answer do
          %{} ->
            signed(200, Map.put_new(answer, "id", id), key, peer)

          {:status, status} ->
            signed(status, %{}, key, peer)

          :unsigned ->
            %Tesla.Env{
              status: 200,
              body: Jason.encode!(%{"status" => "ok"}),
              headers: [{"content-type", "application/json"}]
            }
        end
    end
  end

  @doc "A row linking to a remote PNG, as ingest makes it."
  def hotlink(me, name) do
    assert {:ok, row} =
             Files.save_url_as_media(
               me,
               "https://mocked.local/media/#{name}-#{System.unique_integer([:positive])}.png",
               %{media_type: "image/png", client_name: name, metadata: %{"alt" => "x"}},
               ImageUploader
             )

    row
  end

  @doc "A hotlink row and its `:enqueued` hold, made by the real path: the store job `RemoteMedia.queue/2` enqueues, performed. The provider is mocked with `mock!/1` first."
  def held!(ctx, me, row \\ nil) do
    mock!(ctx)
    row = row || hotlink(me, "a")
    RemoteMedia.queue([row], scope: :public, ap_id: @ap_id)

    assert [job] =
             Oban.Testing.all_enqueued(
               repo: Bonfire.Common.Repo,
               prefix: false,
               worker: RemoteMediaWorker
             )
             |> Enum.filter(&is_binary(&1.args["ap_id"]))

    assert :ok =
             Oban.Testing.perform_job(RemoteMediaWorker, job.args,
               repo: Bonfire.Common.Repo,
               prefix: false
             )

    assert [hold] =
             Bonfire.Common.Config.repo().all(from(h in Hold, where: h.id == ^row.id))

    {row, hold}
  end
end
