defmodule Bonfire.Files.RemoteMediaPresets do
  @moduledoc """
  Where the media of other servers is kept, as a consumer of `Bonfire.Common.Settings.Calm` (as `Bonfire.Common.ObanPresets` is).

  The one stored choice is the preset (`:default`, `:origin`, `:private`, `:all`, `:custom`). Under it, a knob for each scope and kind, `<scope>_<kind>`:

  - scopes: `direct` (a message), `non_public` (a post that is not public), `public`
  - kinds: `image`, `video`, `audio`, `document`
  - values: `:origin` (loaded from where it was posted), `:local_cache` (stored on this instance), `:fasp_cache` (stored by a FASP, which a knob does not name: it is chosen per item from those that support it)

  An item to be cached (`:local_cache` or `:fasp_cache`) shows as a link to its origin until it is stored (see `Bonfire.Files.RemoteMedia.pending?/1`).

  The baseline is worked out when it is read: private media (`direct_*`, `non_public_*`) is kept here, and public media is stored by a FASP if one supports that kind, else loaded from its origin.
  """
  use Bonfire.Common.Settings
  use Bonfire.Common.Localise
  alias Bonfire.Common.Settings.Calm
  alias Bonfire.Common.Types

  @behaviour Calm

  # declared here rather than where `Calm` reads them (one read site for any consumer, with the module as a variable), so that the settings pages list them
  Settings.declare_key([Bonfire.Files.RemoteMediaPresets, :preset],
    name: l("Remote media"),
    description:
      l(
        "Where the media of other servers is kept: loaded from where it was posted, or stored on this instance."
      ),
    scopes: [:instance],
    category: :media,
    # TODO: offer `custom` once the page has a control for the per-kind values: with none stored it loads everything from its origin (it still works when set in config)
    type: {:enum, ~w(default origin private all)},
    labels: %{
      "default" =>
        l(
          "Keep private media here, load public media through a media service that supports it, or else from where it was posted"
        ),
      "origin" => l("Load all media from where it was posted"),
      "private" =>
        l(
          "Keep private media here, load public media from where it was posted, never through a media service"
        ),
      "all" => l("Keep a copy of all media here")
      # "custom" => l("Custom, set per kind of media")
    }
  )

  Settings.declare_key([Bonfire.Files.RemoteMediaPresets, :values],
    name: l("Remote media, per kind"),
    description:
      l(
        "Where each kind of media from other servers is kept, for direct messages, non-public posts and public posts."
      ),
    scopes: [:instance],
    category: :media,
    type: :map
  )

  @scopes [:direct, :non_public, :public]
  @kinds [:image, :video, :audio, :document]
  @values [:origin, :local_cache, :fasp_cache]

  # `:toggles` is read by the engine and stays empty: there are no Level 2 toggles
  @keys [preset: :preset, values: :values, toggles: :toggles]

  @doc "The scopes a knob is for."
  def scopes, do: @scopes

  @doc "The kinds of media a knob is for."
  def kinds, do: @kinds

  @impl Calm
  def knobs, do: for(scope <- @scopes, kind <- @kinds, do: knob(scope, kind))

  defp knob(scope, kind), do: :"#{scope}_#{kind}"

  @impl Calm
  def baseline do
    for scope <- @scopes, kind <- @kinds, into: %{} do
      {knob(scope, kind), baseline_value(scope, kind)}
    end
  end

  defp baseline_value(:public, kind),
    do: if(fasp_supports?(:public, kind), do: :fasp_cache, else: :origin)

  defp baseline_value(_private_scope, _kind), do: :local_cache

  # the baseline is per kind and has no content type, so this only asks whether some FASP could take the kind; `decision/2` asks which one takes a media
  # `Calm` works out the baseline under every preset, but only `:default` uses its values: the other presets set theirs, so they do not ask the FASPs
  defp fasp_supports?(:public, kind),
    do: current_preset() == :default and Bonfire.Files.Fasp.supports_kind?(kind)

  @impl Calm
  def normalize_value(_knob, value) when value in @values, do: value

  def normalize_value(_knob, value) when is_binary(value) do
    case Types.maybe_to_atom!(value) do
      atom when atom in @values -> atom
      _ -> nil
    end
  end

  def normalize_value(_knob, _value), do: nil

  @impl Calm
  def preset_transforms(:origin), do: for(knob <- knobs(), do: {knob, {:set, :origin}})
  def preset_transforms(:all), do: for(knob <- knobs(), do: {knob, {:set, :local_cache}})

  def preset_transforms(:private) do
    for scope <- @scopes, kind <- @kinds do
      {knob(scope, kind), {:set, if(scope == :public, do: :origin, else: :local_cache)}}
    end
  end

  def preset_transforms(_), do: nil

  @doc "The currently-configured preset (from the instance setting / Config), default `:default`."
  def current_preset, do: Calm.current_preset(__MODULE__, @keys[:preset])

  @doc "The sparse knob values currently stored (from the instance setting / Config)."
  def current_overrides, do: Calm.current_values(__MODULE__, @keys[:values])

  @doc "Effective value of every knob: the preset, then the stored values."
  def effective, do: Calm.effective(__MODULE__, @keys)

  @doc "Effective value of one knob."
  def effective(knob), do: Map.get(effective(), knob)

  @doc """
  The kind of a Media row, from its media type: `:image`, `:video`, `:audio`, or `:document` for any other type that has a definition. Nil for a link preview (`link`, `video/embed`...) and for no type.
  """
  def kind(%{media_type: media_type}) when is_binary(media_type) do
    cond do
      String.ends_with?(media_type, "/embed") -> nil
      String.starts_with?(media_type, "image/") -> :image
      String.starts_with?(media_type, "video/") -> :video
      String.starts_with?(media_type, "audio/") -> :audio
      String.contains?(media_type, "/") -> :document
      true -> nil
    end
  end

  def kind(_), do: nil

  @doc """
  Where the file of a Media row, in a scope (`:direct`, `:non_public` or `:public`), is kept: `:origin`, `:local_cache` or `:fasp_cache`. A row with no kind (a link preview) and an unknown scope are loaded from the origin.

  When the knob gives `:fasp_cache`, the FASP for the row's exact content type is asked (`Bonfire.Files.Fasp.provider_for/1`); if none takes it, the row is kept here (`:local_cache`). This asks the FASPs' (cached) features, so it is not free on a cold cache. It only says whether some FASP takes the type, not which: use `Bonfire.Files.Fasp.provider_for/1` for the FASP itself.
  """
  def decision(scope, media) when scope in @scopes do
    case kind(media) do
      nil -> :origin
      kind -> knob(scope, kind) |> effective() |> fasp_if_provider(media)
    end
  end

  def decision(_scope, _media), do: :origin

  defp fasp_if_provider(nil, _media), do: :origin

  defp fasp_if_provider(:fasp_cache, %{media_type: media_type}) do
    if Bonfire.Files.Fasp.provider_for(media_type), do: :fasp_cache, else: :local_cache
  end

  defp fasp_if_provider(value, _media), do: value

  @doc """
  The scope of an object's media, from what its card already holds: a Message is `:direct`; otherwise `:public` when its loaded boundary names the public preset, else `:non_public`. With no boundary loaded (nil, or `:skip_boundary_preload`) or none with a preset, `:public`: the media loads from its origin as before.
  """
  def scope(object_boundary, object_type)

  def scope(_boundary, Bonfire.Data.Social.Message), do: :direct

  def scope(%{preset: preset} = boundary, object_type) when not is_nil(preset) do
    case Bonfire.Common.Utils.maybe_apply(
           Bonfire.Boundaries.Presets,
           :preset_boundary_tuple_from_acl,
           [boundary, object_type],
           fallback_return: nil
         ) do
      {"public", _} -> :public
      {_, _} -> :non_public
      _ -> :public
    end
  end

  def scope(_boundary, _object_type), do: :public
end
