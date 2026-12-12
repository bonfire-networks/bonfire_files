# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.Fasp do
  @moduledoc """
  Which FASP stores a media: the media side of the FASP glue. The FASP side (the peers, their order, the cache of calls to them) is `Bonfire.Fasp.Client` in bonfire_fasp, reached through `Bonfire.Common.Utils.maybe_apply/3`, so there is no provider when bonfire_fasp is off or absent.
  """

  alias Bonfire.Common.Utils

  @capability "rms"

  @doc """
  The FASP that stores a media of `content_type` (a `Fasp.Peer`), or `nil`: the first of the FASPs with `rms` enabled, in the admin's order, whose `features` list the type. A FASP whose `features` can't be read (the call failed, or it lists no content types) counts as accepting any type, in its place; one whose list leaves the type out is skipped. With none the media is stored on this instance.

  The `features` of a FASP are cached (`Bonfire.Fasp.Client.cached_capability_call/3`).
  """
  def provider_for(content_type) when is_binary(content_type) do
    @capability
    |> peers()
    |> Enum.find(&accepts?(&1, content_type))
  end

  defp peers(capability) do
    case Utils.maybe_apply(Bonfire.Fasp.Client, :peers_with_capability, [capability],
           fallback_return: []
         ) do
      peers when is_list(peers) -> peers
      _ -> []
    end
  end

  @doc """
  Whether some FASP with `rms` enabled could store media of a kind (`:image`, `:video`, `:audio` or `:document`, as `Bonfire.Files.RemoteMediaPresets.kind/1` gives): one of them lists a content type of that kind, or lists none, or its `features` can't be read.

  This is only a first answer, per kind: a FASP listing `image/png` makes it true for `:image` although it would refuse `image/webp`. Use `provider_for/1` with the media's content type to know which FASP stores one media.

  It reads the cached `features` of each FASP in turn, so it makes one request per FASP when the cache is empty.
  """
  def supports_kind?(kind) do
    @capability
    |> peers()
    |> Enum.any?(fn peer ->
      case listed_types(peer) do
        :any ->
          true

        types ->
          Enum.any?(types, &(Bonfire.Files.RemoteMediaPresets.kind(%{media_type: &1}) == kind))
      end
    end)
  end

  defp accepts?(peer, content_type) do
    case listed_types(peer) do
      :any -> true
      types -> content_type in types
    end
  end

  defp listed_types(peer) do
    case Utils.maybe_apply(
           Bonfire.Fasp.Client,
           :cached_capability_call,
           [peer, :features, &Fasp.Media.Client.features/1],
           fallback_return: nil
         ) do
      %{content_types: [_ | _] = types} -> types
      _ -> :any
    end
  end
end
