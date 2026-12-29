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

  Settings.declare_settings_category(:media_remote,
    name: l("Remote media"),
    parent: :media,
    order: 1
  )

  # declared here rather than where `Calm` reads them (one read site for any consumer, with the module as a variable), so that the settings pages list them
  Settings.declare_key([Bonfire.Files.RemoteMediaPresets, :preset],
    name: l("Remote media"),
    description:
      l(
        "Where the media of other servers is kept: loaded from where it was posted, or stored on this instance."
      ),
    scopes: [:instance],
    category: :media_remote,
    order: 1,
    type: {:enum, ~w(default origin private all custom)},
    # what `Calm` falls back to when nothing is stored, declared so that the settings page shows it selected
    default: "default",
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
      "all" => l("Keep a copy of all media here"),
      "custom" => l("Custom, set per kind of media")
    }
  )

  Settings.declare_key([Bonfire.Files.RemoteMediaPresets, :values],
    name: l("Remote media, per kind"),
    description:
      l(
        "Where each kind of media from other servers is kept, for direct messages, non-public posts and public posts."
      ),
    scopes: [:instance],
    category: :media_remote,
    order: 2,
    type: :map
  )

  @scopes [:direct, :non_public, :public]
  @kinds [:image, :video, :audio, :document]
  @values [:origin, :local_cache, :fasp_cache]

  # per kind, with no scope: where a public media is kept when its knob says `:fasp_cache` and no provider takes its type, and the declared size above which a media is loaded from its origin (`:none`: no limit)
  @fallbacks [:local_cache, :origin]
  @default_fallback :local_cache
  @fallback_knob_of Map.new(@kinds, &{&1, :"fallback_#{&1}"})
  @max_size_knob_of Map.new(@kinds, &{&1, :"max_size_#{&1}"})
  @fallback_knobs for kind <- @kinds, do: @fallback_knob_of[kind]
  @max_size_knobs for kind <- @kinds, do: @max_size_knob_of[kind]

  # eg. `{:public, :image} => :public_image`
  @scope_kind_knob_of for scope <- @scopes,
                          kind <- @kinds,
                          into: %{},
                          do: {{scope, kind}, :"#{scope}_#{kind}"}

  # `:toggles` is read by the engine and stays empty: there are no Level 2 toggles
  @keys [preset: :preset, values: :values, toggles: :toggles]

  @doc "The scopes a knob is for."
  def scopes, do: @scopes

  @doc "The kinds of media a knob is for."
  def kinds, do: @kinds

  @impl Calm
  def knobs, do: scope_kind_knobs() ++ @fallback_knobs ++ @max_size_knobs

  defp scope_kind_knobs, do: for(scope <- @scopes, kind <- @kinds, do: knob(scope, kind))

  defp knob(scope, kind), do: Map.fetch!(@scope_kind_knob_of, {scope, kind})

  @impl Calm
  def baseline do
    for scope <- @scopes, kind <- @kinds, into: %{} do
      {knob(scope, kind), baseline_value(scope, kind)}
    end
    |> Map.merge(Map.new(@fallback_knobs, &{&1, @default_fallback}))
    |> Map.merge(Map.new(@max_size_knobs, &{&1, :none}))
  end

  defp baseline_value(:public, kind),
    do: if(fasp_supports?(:public, kind), do: :fasp_cache, else: :origin)

  defp baseline_value(_private_scope, _kind), do: :local_cache

  # the baseline is per kind and has no content type, so this only asks whether some FASP could take the kind; `decision/2` asks which one takes a media
  # `Calm` works out the baseline under every preset, but only `:default` uses its values: the other presets set theirs, so they do not ask the FASPs
  defp fasp_supports?(:public, kind),
    do: current_preset() == :default and Bonfire.Files.Fasp.supports_kind?(kind)

  @impl Calm
  def normalize_value(knob, value) when knob in @fallback_knobs do
    case normalize_value(:public_image, value) do
      fallback when fallback in @fallbacks -> fallback
      _ -> nil
    end
  end

  # a whole number of megabytes above 0, or none (an empty number input is none)
  def normalize_value(knob, value) when knob in @max_size_knobs do
    case value do
      size when is_integer(size) and size > 0 -> size
      none when none in [:none, "none", ""] -> :none
      size when is_binary(size) -> parse_size(size)
      _ -> nil
    end
  end

  def normalize_value(_knob, value) when value in @values, do: value

  def normalize_value(_knob, value) when is_binary(value) do
    case Types.maybe_to_atom!(value) do
      atom when atom in @values -> atom
      _ -> nil
    end
  end

  def normalize_value(_knob, _value), do: nil

  defp parse_size(size) do
    case Integer.parse(size) do
      {size, ""} when size > 0 -> size
      _ -> nil
    end
  end

  # the presets set the knobs of a scope and kind only: the fallback and max size knobs keep their baseline
  @impl Calm
  def preset_transforms(:origin),
    do: for(knob <- scope_kind_knobs(), do: {knob, {:set, :origin}})

  def preset_transforms(:all),
    do: for(knob <- scope_kind_knobs(), do: {knob, {:set, :local_cache}})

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

  Only `:public` media goes to a FASP: a FASP stores its copy under a public URL and refuses a non-public object. So for the `:direct` and `:non_public` scopes, a knob of `:fasp_cache` gives `:local_cache`, with or without a provider, and no provider is asked. There is no way to send non-public media to a FASP; keep it here, or load it from the origin with the `:origin` knob.

  For the `:public` scope, when the knob gives `:fasp_cache`, the FASP for the row's exact content type is asked (`Bonfire.Files.Fasp.provider_for/1`); if none takes it, the row goes where the `fallback_<kind>` knob says: `:local_cache` (the default) or `:origin`. This asks the FASPs' (cached) features, so it is not free on a cold cache. It only says whether some FASP takes the type, not which: use `Bonfire.Files.Fasp.provider_for/1` for the FASP itself. The fallback is for the kind, whatever the type, and it is not used for the other scopes (they are kept here).

  The `max_size_<kind>` knob (a whole number of megabytes, as the upload limits are, or `:none` for no limit, the default) loads from the origin any row of that kind that would be cached (`:local_cache` or `:fasp_cache`), in every scope, when its declared size (`metadata["size"]`, in bytes) is above it (converted with `Bonfire.Files.normalise_size/2`); no FASP is asked for it. Only a size the origin declared as a number counts: a row with no size, or one that is not a number, is not limited here (`Bonfire.Files.cache_remote/2` still refuses a declared size above the limit of the file's definition). A row the knob already loads from the origin stays there.
  """
  def decision(scope, media) when scope in @scopes do
    case kind(media) do
      nil ->
        :origin

      kind ->
        # worked out once: the baseline can ask the FASPs
        effective = effective()

        effective[knob(scope, kind)]
        |> origin_if_over_max_size(effective[@max_size_knob_of[kind]], media)
        |> fasp_if_provider(scope, effective[@fallback_knob_of[kind]], media)
    end
  end

  def decision(_scope, _media), do: :origin

  @doc """
  Where a row goes when the provider that was to store it can't: the `fallback_<kind>` knob of its kind, `:local_cache` or `:origin`. A row with no kind (a link preview) is `:origin`.

  This is the knob alone: it does not look at the scope or at the max size, which `decision/2` already applied when it chose the provider.
  """
  def fallback(media) do
    case kind(media) do
      nil -> :origin
      kind -> effective(@fallback_knob_of[kind]) || @default_fallback
    end
  end

  # the knob is in megabytes, as the upload limits are; the declared size is in bytes
  defp origin_if_over_max_size(value, max, %{metadata: %{"size" => size}})
       when value in [:local_cache, :fasp_cache] and is_integer(max) and is_integer(size) do
    if size > Bonfire.Files.normalise_size(max), do: :origin, else: value
  end

  defp origin_if_over_max_size(value, _max, _media), do: value

  defp fasp_if_provider(nil, _scope, _fallback, _media), do: :origin

  defp fasp_if_provider(:fasp_cache, :public, fallback, %{media_type: media_type}) do
    if Bonfire.Files.Fasp.provider_for(media_type),
      do: :fasp_cache,
      # the `:custom` preset has only the knobs that were stored: no fallback stored is the default
      else: fallback || @default_fallback
  end

  # only public media goes to a provider, so no provider is asked for the other scopes
  defp fasp_if_provider(:fasp_cache, _scope, _fallback, _media), do: :local_cache

  defp fasp_if_provider(value, _scope, _fallback, _media), do: value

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
