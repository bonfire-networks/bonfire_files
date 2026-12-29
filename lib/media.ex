# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.Media do
  use Needle.Pointable,
    otp_app: :bonfire_files,
    table_id: "30NF1REF11ESC0NTENT1SGREAT",
    source: "bonfire_files_media"

  use Bonfire.Common.Utils

  import Bonfire.Common.Config, only: [repo: 0]
  import Ecto.Query, only: [select: 3]
  import ActivityPub.Config, only: [is_in: 2]

  alias Ecto.Changeset
  alias Bonfire.Files
  alias Bonfire.Files.Media
  alias Bonfire.Files.Media.Queries

  # schema.org's `Article` and all its subtypes, from https://schema.org/version/latest/schemaorg-current-https-types.csv
  @article_types ~w(Article APIReference AdvertiserContentArticle AnalysisNewsArticle AskPublicNewsArticle BackgroundNewsArticle BlogPosting DiscussionForumPosting LiveBlogPosting MedicalScholarlyArticle NewsArticle OpinionNewsArticle Report ReportageNewsArticle ReviewNewsArticle SatiricalArticle ScholarlyArticle SocialMediaPosting TechArticle)
  # schema.org's `VideoObject` and its subtypes, and ActivityStreams' `Video` (a PeerTube video federated to us)
  @video_types ~w(VideoObject VideoObjectSnapshot MusicVideoObject Video)

  @behaviour Bonfire.Common.QueryModule
  @behaviour Bonfire.Common.ContextModule
  @behaviour Bonfire.Common.SchemaModule
  @impl true
  def schema_module, do: __MODULE__
  @impl true
  def context_module, do: __MODULE__
  @impl true
  def query_module, do: Queries

  @behaviour Bonfire.Federate.ActivityPub.FederationModules
  # NOTE: Page objects are a reference to an external resource (eg. a link or media) as as opposed to an Article object which comes with contents.
  def federation_module, do: ["Page", "Video", "Image", "Document", "PodcastEpisode", "Audio"]

  # @type t :: %__MODULE__{}

  pointable_schema do
    # has_one(:preview, __MODULE__)
    belongs_to(:creator, Needle.Pointer)

    # old path info from Waffle
    field(:path, :string)

    # new File data from Entrepot
    field :file, Entrepot.Ecto.Type
    # field(:file, :map, virtual: true)

    field(:size, :integer)
    field(:media_type, :string)
    field(:metadata, :map)

    field(:deleted_at, :utc_datetime_usec)

    # not stored on the media: whether it is the cover image of the object it was read with or attached to (kept on the link row, see `Bonfire.Files`). Set by `Bonfire.Files.upload/5` and `Bonfire.Files.media_preloader/0`; nil on any other load
    field(:primary_image, :boolean, virtual: true)
  end

  @create_required ~w(path size media_type creator_id)a
  @cast @create_required ++ ~w(id metadata)a

  defp changeset(media \\ %__MODULE__{}, creator, attrs)

  defp changeset(media, creator, %{url: url} = attrs) when is_binary(url) do
    common_changeset(media, creator, attrs)
  end

  defp changeset(media, creator, attrs) do
    cs =
      common_changeset(media, creator, attrs)
      |> upload_changeset(attrs)

    case Bonfire.Files.remote_url(nil, cs.changes, nil, cache: false) do
      "http" <> _ ->
        #  NOTE: need to avoid storing expiring presigned URLs in DB
        Changeset.cast(cs, %{path: nil}, @cast)

      url when is_binary(url) ->
        Changeset.cast(cs, %{path: url}, @cast)

      _ ->
        # dunno
        cs
    end
  end

  defp common_changeset(media, _user, attrs) do
    base_changeset(media, attrs)
    |> Changeset.validate_required(@create_required)
    |> Changeset.validate_length(:media_type, max: 255)

    # |> debug()
  end

  defp base_changeset(media, attrs) do
    media
    |> Changeset.cast(attrs, @cast)
  end

  # the file is already stored (a reused upload): the row holds its locator, and nothing is stored again
  defp upload_changeset(changeset, %{file: %Entrepot.Locator{} = locator}) do
    Changeset.put_change(changeset, :file, locator)
  end

  defp upload_changeset(changeset, attrs) do
    changeset
    |> Bonfire.Files.CapsuleIntegration.Attacher.upload(:file, attrs)
  end

  @doc """
  Puts a stored file on a row that has none (a link to a remote file), as `insert/4` does for a new row: `attrs[:file]` is what was stored (or the locator of a file already stored), `file_info` is what is known of it. The row keeps its id and its metadata (the file's is merged over it, so a width the attachment declared does not sit beside the measured one), its `media_type` and `size` become those of what was stored, and its `path` the storage locator.
  """
  def update_file(creator, %Media{} = media, %{path: _}, file_info, attrs) do
    metadata =
      Map.merge(
        string_keys(media.metadata),
        Map.merge(Map.get(attrs, :metadata) || %{}, file_info || %{})
        |> Map.drop([:id, :size, :media_type])
        |> Enums.filter_empty(%{})
        |> string_keys()
      )

    # no `path` is given: `changeset/3` takes it from the stored file (the row's own is the origin URL, which must not stay)
    attrs =
      attrs
      |> Map.put(:size, file_info[:size])
      |> Map.put(:media_type, file_info[:media_type] || media.media_type)
      |> Map.put(:module, file_info[:module])
      |> Map.put(:creator_id, media.creator_id)
      |> Map.put(:metadata, metadata)

    # `creator_id` and `media_type` are blanked first so that the cast makes them changes: the storage prefix and content type are read from the changes, which an unchanged value would not be
    %{media | creator_id: nil, media_type: nil}
    |> changeset(creator, attrs)
    |> drop_origin_path()
    |> repo().update()
  end

  # the stored file has no `path` of its own (a presigned URL is never stored): the origin URL does not stay in its place
  defp drop_origin_path(%Changeset{} = cs) do
    case {Changeset.fetch_change(cs, :path), Changeset.get_field(cs, :path)} do
      {:error, "http" <> _} -> Changeset.put_change(cs, :path, nil)
      _ -> cs
    end
  end

  defp string_keys(%{} = map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)
  defp string_keys(_), do: %{}

  def insert(creator, %{path: path} = file, file_info, attrs) do
    with {:ok, media} <- insert(creator, path, file_info, attrs) do
      {:ok, Map.put_new(media, :file, file)}
    end
  end

  def insert(creator, url_or_path, file_info, attrs) do
    meta_attrs = Map.get(attrs, :metadata) || %{}

    metadata =
      Map.merge(
        meta_attrs,
        file_info || %{}
      )
      |> Map.drop([:id, :size, :media_type])
      |> Enums.filter_empty(%{})

    attrs =
      attrs
      |> Map.put(:id, file_info[:id])
      |> Map.put_new(:file, url_or_path)
      |> Map.put(:path, url_or_path)
      |> Map.put(:size, file_info[:size])
      |> Map.put(
        :media_type,
        # use the first non-blank media_type from any source; fall back to "remote" only when none
        # provide one (e.g. a still-transcoding PeerTube Video with no playable file). See #1728.
        # TODO: re-fetch such pending/transcoding objects later so they resolve to the real media:
        # https://github.com/bonfire-networks/bonfire-app/issues/2070
        Enums.filter_empty(meta_attrs[:media_type], nil) ||
          Enums.filter_empty(attrs[:media_type], nil) ||
          Enums.filter_empty(file_info[:media_type], nil) || "remote"
      )
      |> Map.put(:module, file_info[:module])
      |> Map.put(:creator_id, Types.uid(creator) || "0AND0MSTRANGERS0FF1NTERNET")
      |> Map.put(:metadata, metadata)

    with {:ok, media} <- repo().insert(changeset(creator, attrs)) do
      {:ok, Map.put(media, :creator, creator)}
    end

    # |> debug
  end

  def one(filters, _opts \\ []), do: repo().single(Queries.query(Media, filters))

  def many(filters \\ [], _opts \\ []), do: {:ok, repo().many(Queries.query(Media, filters))}

  def get_by_path(url) when is_binary(url) do
    one(path: url)
  end

  def get_by_path(_) do
    {:error, :not_found}
  end

  @doc "Updates a media. Only its creator or an instance admin can, unless `skip_boundary_check: true`."
  def update(user, %{} = media, updates, opts \\ []) do
    if may_modify?(user, media, opts) do
      base_changeset(media, updates)
      |> repo().update()
    else
      {:error, :unauthorized}
    end
  end

  @doc "Whether `user` may update or delete `media`: its creator, an instance admin, or any caller passing `skip_boundary_check: true`."
  def may_modify?(user, media, opts \\ []) do
    cond do
      opts[:skip_boundary_check] == true -> true
      is_nil(user) -> false
      Types.uid(user) == media.creator_id -> true
      true -> maybe_apply(Bonfire.Me.Accounts, :is_admin!, [user], fallback_return: false) == true
    end
  end

  @doc """
  Whether `opts[:current_user]` (or a guest, when it's nil) may see `media`: its creator, or whoever may see the `Media` itself (when it was published on its own, see `publish/3`) or one of the objects it's attached to. Two indexed queries (the objects it's attached to, then one boundarised `EXISTS` over them and the `Media`), except for its creator. Pass `skip_boundary_check: true` to skip them.
  """
  def visible?(media, opts) when is_list(opts) do
    user = opts[:current_user]

    cond do
      opts[:skip_boundary_check] == true -> true
      not is_nil(user) and Types.uid(user) == media.creator_id -> true
      true -> visible_to?(Types.uid!(media), user)
    end
  end

  # `bonfire_boundaries` compiles after this extension, so its checks are called at runtime
  defp visible_to?(media_id, user) do
    import Ecto.Query

    attached_to =
      from(f in Bonfire.Files, where: f.media_id == ^media_id, select: f.id)
      |> repo().all()

    maybe_apply(
      Bonfire.Boundaries,
      :pointer_permitted?,
      [[media_id | attached_to], [current_user: user]],
      fallback_return: false
    ) == true
  end

  def update_by(filters, updates) do
    Queries.query(Media, filters)
    |> Ecto.Query.exclude(:order_by)
    |> repo().update_all(set: updates)
  end

  @doc """
  Delete an upload, removing it from indexing, but the files remain available.
  """
  @spec soft_delete(Media.t()) :: {:ok, Media.t()} | {:error, Changeset.t()}
  def soft_delete(%Media{} = media) do
    Bonfire.Common.Repo.Delete.soft_delete(media)
  end

  @doc "Whether an object other than `except_object` has `media` attached. A Media is shared by everything that links its URL (`maybe_fetch_and_save/3` reuses it), so it is deleted only once no other object holds it."
  def attached_elsewhere?(media, except_object \\ nil) do
    import Ecto.Query

    query = from(f in Bonfire.Files, where: f.media_id == ^Types.uid!(media))

    case Types.uid(except_object) do
      nil -> query
      except_id -> where(query, [f], f.id != ^except_id)
    end
    |> repo().exists?()
  end

  @doc "Whether anything other than `except_object` still references `media`: an object it is attached to, an edge pointing at it (eg. a user's alias), or a column that points straight at a Media row (declared by the owning extension in config `[Bonfire.Files.Media, :referenced_by]` as `{schema, [fields]}`, eg. a profile's icon). A Media is shared by everything that links its URL, so whoever deletes it must first check this. Runs one EXISTS query per reference kind (only on delete paths), stopping at the first hit."
  def referenced_elsewhere?(media, except_object \\ nil) do
    import Ecto.Query
    media_id = Types.uid!(media)

    attached_elsewhere?(media, except_object) or
      repo().exists?(from(e in Bonfire.Data.Edges.Edge, where: e.object_id == ^media_id)) or
      referenced_by_column?(media_id)
  end

  defp referenced_by_column?(media_id) do
    import Ecto.Query

    Bonfire.Common.Config.get([__MODULE__, :referenced_by], [])
    |> Enum.any?(fn {schema, fields} ->
      # an extension that isn't enabled has nothing to reference the media
      Code.ensure_loaded?(schema) and function_exported?(schema, :__schema__, 1) and
        Enum.any?(List.wrap(fields), fn field ->
          repo().exists?(from(r in schema, where: field(r, ^field) == ^media_id))
        end)
    end)
  end

  @doc """
  Delete an upload, removing any associated files.
  """
  @spec hard_delete(atom, Media.t(), keyword) :: :ok | {:error, Changeset.t()}
  def hard_delete(module \\ nil, %Media{} = media, opts \\ []) do
    user = current_user(opts)

    if may_modify?(user, media, opts) do
      repo().transaction(fn ->
        with {:ok, media} <- repo().delete(media),
             {:ok, deleted} <-
               Files.delete_files(module, media |> debug("sddssd"),
                 creator_id: media.creator_id,
                 skip_boundary_check: true
               )
               |> debug("deletttt") do
          {:ok, deleted}
        end
      end)
    else
      {:error, :unauthorized}
    end
  end

  @doc false
  def hard_delete_soft_deleted_files() do
    hard_delete_by(deleted: true)
  end

  defp hard_delete_by(filters) do
    {_num, list} =
      Queries.query(Media)
      |> select([c], c)
      |> Queries.filter(filters)
      |> repo().delete_many()

    # FIXME: doesn't cleanup files
    list
    |> Enum.map(&Files.delete_files/1)
  end

  def media_label(%{metadata: metadata} = _media), do: media_label(metadata)

  # NOTE: reads from `json_ld` use `ed` rather than the `e` macro: JSON-LD arrives as an array as often as a single object (`@graph`, or a page describing several entities — which is why `Files.is_research?/2` handles both), and only `ed` searches into a list for a key. `e` asks Pathex for a path, and Pathex can't index a list by a string key.
  def media_label(%{} = metadata) do
    json_ld = e(metadata, "json_ld", nil)

    case (e(metadata, "label", nil) || e(metadata, :label, nil) || e(metadata, "title", nil) ||
            e(metadata, "wikibase", "title", nil) ||
            e(metadata, "crossref", "title", nil) || e(metadata, "oembed", "title", nil) ||
            ed(json_ld, "name", nil) ||
            ed(json_ld, "attachment", "name", nil) ||
            e(metadata, "atom", "title", nil) || e(metadata, "rss", "title", nil) ||
            e(metadata, "facebook", "title", nil) ||
            e(metadata, "twitter", "title", nil) ||
            e(metadata, "other", "title", nil) ||
            e(metadata, "orcid", "title", "title", nil) ||
            e(metadata, "zenodo", "title", nil) ||
            e(metadata, "rss", "channel", "title", nil))
         |> unwrap() do
      "Just a moment" <> _ -> nil
      %{"value" => value} -> value
      other -> other
    end
  end

  def media_label(_), do: nil

  @doc """
  The author-provided alt text of a media (what an image shows), which is also what AS2 puts in an attachment's `name`.

  Greedy (the default) falls back to the label, since a caption still describes the media better than nothing.
  """
  def media_alt(media, greedy? \\ true)
  def media_alt(%{metadata: metadata} = _media, greedy?), do: media_alt(metadata, greedy?)
  def media_alt(metadata, false), do: e(metadata, "alt", nil)

  def media_alt(metadata, _true),
    do: media_alt(metadata, false) || media_label(metadata) |> Bonfire.Common.Text.text_only()

  def media_label_and_alt(media) do
    [
      media_label(media) |> Bonfire.Common.Text.text_only(),
      media_alt(media, false) |> Bonfire.Common.Text.text_only()
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.join(" — ")
    |> case do
      "" -> nil
      combined -> combined
    end
  end

  @doc "A one-line caption for a media: its label and alt text (see `media_label_and_alt/1`), else its description, as plain text. Nil when it has none of these."
  def media_caption(media) do
    media_label_and_alt(media) || description(media) |> Bonfire.Common.Text.text_only()
  end

  # an SSO link's Media keeps the provider's tokens under the provider's key, for the server to call the provider with (see `Bonfire.OpenID.Client.link_provider_alias/4`)
  @secret_token_keys ~w(access_token refresh_token id_token)

  @doc "A media's metadata for API clients: the width, height and blurhash its stored file adds (only those: the file's other keys are not for API clients), the media's own keys first, without the tokens an SSO link keeps"
  def metadata(%{metadata: metadata} = media) do
    case media do
      # atom keys on a fresh upload, strings once read back
      %{file: %{metadata: %{} = file_metadata}} ->
        file_metadata
        |> Map.new(fn {key, value} -> {to_string(key), value} end)
        |> Map.take(["width", "height", "blurhash"])
        |> Map.merge(metadata || %{})
        |> put_preset_dimensions(media)

      _ ->
        metadata || %{}
    end
    |> Map.new(fn
      {key, %{} = value} -> {key, Map.drop(value, @secret_token_keys)}
      key_value -> key_value
    end)
  end

  def metadata(_), do: %{}

  # an upload records its width and height only where they differ from its definition's preset size (see `Bonfire.Files.Definition`), so a row with none is at the preset
  defp put_preset_dimensions(%{"width" => _, "height" => _} = metadata, _media), do: metadata

  defp put_preset_dimensions(metadata, media) do
    with module when not is_nil(module) <- Bonfire.Files.media_module(media),
         {width, height} <- Bonfire.Common.Utils.maybe_apply(module, :preset_size, []) do
      Map.put_new(metadata, "width", width) |> Map.put_new("height", height)
    else
      _ -> metadata
    end
  end

  def description(%{metadata: metadata} = _media), do: description(metadata)

  # see the NOTE on `media_label/2` for why `json_ld` is read with `ed` rather than `e`
  def description(%{} = metadata) do
    json_ld = e(metadata, "json_ld", nil)

    # A user-supplied description (e.g. set via `uploadMedia`) is stored at the top level; check it before falling back to fetched OG/oEmbed metadata.
    # AS2 `summary` is the object's own precis, and what we send ourselves when a link Media federates as a `Page`
    (e(metadata, "description", nil) ||
       ed(json_ld, "description", "content", nil) || ed(json_ld, "description", nil) ||
       ed(json_ld, "summary", nil) ||
       e(metadata, "facebook", "description", nil) ||
       e(metadata, "twitter", "description", nil) ||
       e(metadata, "rss", "description", nil) ||
       e(metadata, "other", "description", nil) ||
       ed(json_ld, "headline", nil) ||
       e(metadata, "oembed", "abstract", nil) ||
       e(metadata, "atom", "summary", "value", nil) ||
       e(metadata, "rss", "channel", "description", nil) ||
       ed(json_ld, "content", nil) ||
       e(metadata, "atom", "content", "value", nil))
    |> unwrap()
  end

  def description(_), do: nil

  @doc """
  What kind of player a link's page embeds, from the metadata fetched for it: `"Audio"` for an oEmbed of type `audio`, `"Video"` for any other embeddable player (an oEmbed `video`, a `rich` one with an https iframe, an Open Graph video, a PeerTube video), else nil. What a federated link's FEP-8967 `preview` gives as its `type`, so a receiver knows to fetch the player.
  """
  def player_type(%{metadata: metadata}), do: player_type(metadata)

  def player_type(%{} = metadata) do
    oembed_type = e(metadata, "oembed", "type", nil)

    cond do
      oembed_type == "audio" and embed_iframe?(metadata) ->
        "Audio"

      oembed_type == "video" and embed_iframe?(metadata) ->
        "Video"

      oembed_type == "rich" and embed_iframe?(metadata) ->
        "Video"

      og_video_player?(metadata) ->
        "Video"

      # an article with a clip in it says it's both: it's an article
      json_ld_type?(e(metadata, "json_ld", nil), @video_types) and not article_page?(metadata) ->
        "Video"

      true ->
        nil
    end
  end

  def player_type(_), do: nil

  @doc "Whether a `media_type` (or a media's) is `video/embed` or `audio/embed`: a link preview with a player, which is never a file to play."
  def embed_type?(%{media_type: media_type}), do: embed_type?(media_type)

  def embed_type?(media_type) when is_binary(media_type),
    do: String.ends_with?(media_type, "/embed")

  def embed_type?(_), do: false

  @doc """
  Whether a link's oEmbed gives a player to put in an iframe: its `html` has an https iframe, and no `<blockquote>`. An article embed (WordPress and most news sites) is a quote of the post plus an iframe of it, and a social post (TikTok, X) is a quote plus a script: neither plays anything. Some news sites give a `rich` oEmbed that is only an iframe of a card of the article, with no quote: a `rich` one on a page that says it's an article (`article_page?/1`) doesn't play anything either.
  """
  def embed_iframe?(%{metadata: metadata}), do: embed_iframe?(metadata)

  def embed_iframe?(%{} = metadata) do
    case e(metadata, "oembed", "html", nil) do
      html when is_binary(html) ->
        Regex.match?(~r/<iframe[^>]*src=["']https:\/\//i, html) and
          not Regex.match?(~r/<blockquote/i, html) and
          not (e(metadata, "oembed", "type", nil) == "rich" and article_page?(metadata))

      _ ->
        false
    end
  end

  def embed_iframe?(_), do: false

  @doc "Whether a link's page says it's an article: an Open Graph `article` type, or a JSON-LD object of one of the `@article_types`."
  def article_page?(%{} = metadata) do
    String.starts_with?(to_string(e(metadata, "facebook", "type", nil) || ""), "article") or
      json_ld_type?(e(metadata, "json_ld", nil), @article_types)
  end

  def article_page?(_), do: false

  @doc """
  Whether a link's JSON-LD (one object, or a list of them) has an object of one of `types`. An object's type is its `@type`, as a page gives it, or its `type`, as an ActivityPub object gives it; either can be one type or a list, and a full IRI (`https://schema.org/NewsArticle`) counts as its last segment.
  """
  def json_ld_type?(json_ld, types) when is_list(json_ld),
    do: Enum.any?(json_ld, &json_ld_type?(&1, types))

  def json_ld_type?(%{} = json_ld, types) do
    (e(json_ld, "@type", nil) || e(json_ld, "type", nil))
    |> List.wrap()
    |> Enum.any?(&(json_ld_type_name(&1) in types))
  end

  def json_ld_type?(_, _), do: false

  defp json_ld_type_name(type) when is_binary(type) do
    case Regex.run(~r{^https?://schema\.org/(.+)$}, type) do
      [_, name] -> name
      _ -> type
    end
  end

  defp json_ld_type_name(type), do: to_string(type)

  @doc "Whether a link's page gives a video player in its Open Graph: a `video*` type and an https `og:video` URL to put in an iframe (a film's page on IMDb or archive.org is `video.movie` with nothing to play)."
  def og_video_player?(%{metadata: metadata}), do: og_video_player?(metadata)

  def og_video_player?(%{} = metadata) do
    String.starts_with?(e(metadata, "facebook", "type", nil) || "", "video") and
      String.starts_with?(og_video_url(metadata) || "", "https://")
  end

  def og_video_player?(_), do: false

  @doc "A link's Open Graph `og:video` URL, from its media or metadata. Unfurl gives a plain URL, or a map when the page sets `og:video:secure_url`, `og:video:type`… (the https `secure_url` first), or a list when it sets several."
  def og_video_url(%{metadata: metadata}), do: og_video_url(metadata)

  def og_video_url(%{} = metadata),
    do: player_url_value(e(metadata, "facebook", "video", nil))

  def og_video_url(_), do: nil

  @doc "A link's Twitter card `twitter:player` URL, from its media or metadata. Unfurl gives a plain URL, or a map when the page sets `twitter:player:width`, `twitter:player:height`…"
  def twitter_player_url(%{metadata: metadata}), do: twitter_player_url(metadata)

  def twitter_player_url(%{} = metadata),
    do: player_url_value(e(metadata, "twitter", "player", nil))

  def twitter_player_url(_), do: nil

  defp player_url_value(url) when is_binary(url), do: url

  defp player_url_value(%{} = player),
    do: player_url_value(player["secure_url"]) || player_url_value(player["url"])

  defp player_url_value([first | _]), do: player_url_value(first)
  defp player_url_value(_), do: nil

  @doc """
  URL of the cover image for a media, resolved from the metadata we fetched for it.

  Returns nil when the only candidate is the site's favicon (see `reject_site_icon/2`).
  """
  def preview_image_url(media) do
    metadata_image_url(media)
    |> unwrap()
    |> reject_site_icon(media)
  end

  @doc """
  The cover image a media's metadata offers, in preference order, before `preview_image_url/1` vets it.

  Callers that have their own fallback (a UI that can show the media itself) use this and vet the result themselves.
  """
  def metadata_image_url(%{media: %{id: _} = media}), do: metadata_image_url(media)

  def metadata_image_url(%{} = media) do
    # tile images are often good previews; OG images are sometimes nested; an AP `icon` can be one object or an array (eg. PeerTube); `json_ld` covers PeerTube videos and `preview` covers Mastodon ones
    # `ed`, since AS2 lets `image` be an array of Images and returning the Image object rather than its url would hand back a map where a URL string is expected
    # a received AS2 object keeps its cover under `json_ld`, since that is where the whole object is stored
    # Unfurl nests `twitter:image:alt` / `og:image:alt` under the image, which then becomes a `%{"url", "alt"}` map (or `%{"alt"}` alone), so these go through `extract_ap_icon_url/1` too
    extract_ap_icon_url(e(media, :metadata, "oembed", "thumbnail_url", nil)) ||
      extract_ap_icon_url(e(media, :metadata, "twitter", "image", nil)) ||
      extract_ap_icon_url(e(media, :metadata, "facebook", "image", nil)) ||
      extract_ap_icon_url(e(media, :metadata, "image", nil)) ||
      extract_ap_icon_url(ed(media, :metadata, "json_ld", "image", nil)) ||
      extract_ap_icon_url(e(media, :metadata, "icon", nil)) ||
      extract_ap_icon_url(ed(media, :metadata, "json_ld", "icon", nil)) ||
      extract_ap_icon_url(e(media, :metadata, "preview", nil)) ||
      extract_ap_icon_url(e(media, :metadata, "other", "msapplication-TileImage", nil)) ||
      extract_ap_icon_url(e(media, :metadata, "other", "apple-touch-icon", nil)) ||
      extract_ap_icon_url(e(media, :metadata, "other", "og:image", nil)) ||
      extract_ap_icon_url(e(media, :metadata, "other", "og:image:url", nil)) ||
      Bonfire.Common.Media.thumbnail_url(media)
  end

  def metadata_image_url(_), do: nil

  @doc """
  Discard a candidate cover image that is really the site's favicon.

  Some sites publish their favicon as `og:image`; keeping the distinction lets link cards use the compact favicon layout rather than stretching an icon into a cover.
  """
  def reject_site_icon(preview, media) when is_binary(preview) do
    favicon =
      media
      |> e(:metadata, "favicon", nil)
      |> unwrap()

    if preview == favicon, do: nil, else: preview
  end

  def reject_site_icon(preview, _media), do: preview

  @doc """
  Resolve an ActivityStreams image value (an actor's `icon` or `image`, a preview, ...) to one URL string, or `nil`.

  AS2 lets the value be a URL string, an Image or Link object, or a list of them, and lets an object's `url` be a string, a Link object (with an `href`) or a list too. A list resolves to its largest entry, for the best quality thumbnail.
  """
  def extract_ap_icon_url(icons) when is_list(icons) do
    icons
    |> Enum.filter(&(is_map(&1) or is_binary(&1)))
    |> Enum.max_by(&ap_image_area/1, fn -> nil end)
    |> extract_ap_icon_url()
  end

  def extract_ap_icon_url(%{} = icon),
    do: extract_ap_icon_url(Map.get(icon, "url")) || extract_ap_icon_url(Map.get(icon, "href"))

  def extract_ap_icon_url(url) when is_binary(url), do: url
  def extract_ap_icon_url(_), do: nil

  # some servers send the sizes as strings, or not as numbers at all (which count as 0)
  defp ap_image_area(%{} = icon),
    do: Types.maybe_to_integer(icon["width"], 0) * Types.maybe_to_integer(icon["height"], 0)

  defp ap_image_area(_url), do: 0

  def unwrap(list) when is_list(list) do
    List.first(list)
    # |> unwrap()
  end

  def unwrap(other) do
    other
    # |> to_string()
  end

  def ap_publish_activity(subject, verb, media) do
    # media = repo().preload(media, [:replied, activity: [:tags]])
    # context = Threads.ap_prepare(Threads.ap_prepare(uid(e(media, :replied, :thread_id, nil))))

    # the interaction policy + canonical URLs below need the actor type & locality
    subject = repo().maybe_preload(subject, [:shared_user, character: [:peered]], prune: true)

    {:ok, actor} = ActivityPub.Actor.get_cached(pointer: subject)

    # Address from the object's boundaries rather than assuming public. `publish/3` is only reached for an EXPLICIT publish carrying an intentional boundary (the GraphQL caller requires `to_boundary`/`to_circles`), so media that was never published is unaffected — it never federated.
    is_public = Bonfire.Boundaries.object_public?(media)

    recipients =
      Bonfire.Federate.ActivityPub.AdapterUtils.determine_recipients(subject, media, is_public)

    object = %{
      # Pin the AP `id` to this instance's canonical object URL so it matches the
      # host that serves it. Without this, normalisation falls back to `url` (the
      # external article URL for an embedded-comments Media), producing an
      # id/host mismatch that remote servers reject on fetch.
      "id" => ActivityPub.Object.object_url(uid(media)),
      "type" => "Page",
      "actor" => actor.ap_id,
      # Mastodon & co. read authorship from `attributedTo` on the object, not from `actor`
      "attributedTo" => actor.ap_id,
      "name" => media_label_and_alt(media),
      "summary" => description(media),
      "url" => Bonfire.Common.Media.media_url(media)
      # addressing (`to`/`cc`/`bcc`/`audience`) is applied below, for the activity and this object together, so neither can be forgotten
      # "context" => context,
      # "inReplyTo" => Threads.ap_prepare(uid(e(media, :replied, :reply_to_id, nil)))
    }

    object =
      object
      # the cover image we already resolved, so a receiver has something to render without fetching the origin
      |> Enums.maybe_put("image", Files.ap_image_object(preview_image_url(media)))
      # who may interact, in both vocabularies at once, from the same boundary check the object is already governed by
      |> Map.merge(
        Bonfire.Federate.ActivityPub.AdapterUtils.ap_prepare_outgoing_interaction_policy(
          subject,
          media,
          mentioned_characters: recipients[:mentioned_characters]
        )
      )

    params =
      %{
        actor: actor,
        # context: context,
        object: object,
        pointer: uid(media)
      }
      # to/cc/bcc/audience, on the activity and the object, in one place
      |> Bonfire.Federate.ActivityPub.AdapterUtils.put_addressing(recipients)

    if verb == :edit, do: ActivityPub.update(params), else: ActivityPub.create(params)
  end

  # `extra_opts` carries `publish_in`, the group(s) the activity was addressed to, derived once at the ingest seam. Media runs no epic, so `maybe_tag/3` is what files it as the group's.
  def ap_receive_activity(creator, activity, object, extra_opts \\ [])

  # an `Update` of something we hold as a media (eg. PeerTube's, sent each time a video gets views): what we keep of it is updated, rather than another made. What it points to may be something else a type we take became (a post, from a `Page` with text), handled as any other
  def ap_receive_activity(
        creator,
        %{data: %{"type" => "Update"}} = activity,
        %{pointer_id: pointer_id, data: %{} = object_data} = object,
        extra_opts
      )
      when is_binary(pointer_id) do
    case one(id: pointer_id) do
      {:ok, media} ->
        update(nil, media, %{metadata: Map.put(media.metadata || %{}, "json_ld", object_data)},
          skip_boundary_check: true
        )

      _not_a_media ->
        receive_object(creator, activity, object, extra_opts)
    end
  end

  def ap_receive_activity(creator, activity, object, extra_opts),
    do: receive_object(creator, activity, object, extra_opts)

  # A threadiverse LINK post with no comment of its own is the link: a `Media` whose path is the `Link`'s href. Lemmy also sends the link's thumbnail in `image`, which is kept in `json_ld` as the card's fallback image, rather than becoming the media itself (that showed a link post as a picture, losing the link). Never shared with another post linking the same page, since this media is the post, with its own title and replies.
  # Matched by pattern, so only a `Link` that is the FIRST attachment: one further down the list gets the image or post handling below instead. Every implementation we have captures of (Lemmy, PieFed, Mbin) sends a link post's `Link` alone.
  defp receive_object(
         creator,
         activity,
         %{
           data:
             %{"type" => "Page", "attachment" => [%{"type" => "Link"} = link | _]} = object_data
         } =
           ap_object,
         extra_opts
       )
       when not is_map_key(object_data, "content") or
              :erlang.map_get("content", object_data) in [nil, ""] do
    href =
      e(link, "href", nil) ||
        link
        |> Map.get("url")
        |> List.wrap()
        |> Enum.find_value(fn
          %{"href" => href} -> href
          href when is_binary(href) -> href
          _ -> nil
        end)

    # our own preview, unless the link came with text of its own (FEP-8967 `preview`)
    unfurled =
      with false <- Files.link_text?(link),
           {:ok, %{} = meta} when not is_struct(meta) <- unfurl(href) do
        Map.drop(meta, [:canonical_url])
      else
        _ -> %{}
      end

    {boundary, to_circles} =
      Bonfire.Federate.ActivityPub.AdapterUtils.incoming_boundary_circles(activity, ap_object)

    create_and_publish(
      creator,
      href || object_data["id"],
      link["mediaType"] || "text/html",
      0,
      Map.put(unfurled, :json_ld, object_data),
      boundary: boundary,
      to_circles: to_circles,
      publish_in: extra_opts[:publish_in],
      ap_object: ap_object
    )
  end

  # a link post WITH a comment is a post: its title, the comment as the body, and the link attached (`Bonfire.Files.ap_receive_attachments/3` makes the thumbnail the link's fallback preview)
  defp receive_object(
         creator,
         activity,
         %{data: %{"type" => "Page", "attachment" => [%{"type" => "Link"} | _]}} = object,
         extra_opts
       ) do
    maybe_apply(Bonfire.Posts, :ap_receive_activity, [creator, activity, object, extra_opts])
  end

  # handle images from Lemmy and the like
  defp receive_object(
         creator,
         activity,
         %{data: %{"type" => "Page", "image" => %{"url" => media_url}} = object_data} = ap_object,
         extra_opts
       ) do
    debug(activity, "activity")
    warn(object_data, "WIP - for lemmy 'Page' links")

    {boundary, to_circles} =
      Bonfire.Federate.ActivityPub.AdapterUtils.incoming_boundary_circles(activity, ap_object)

    with {:ok, activity} <-
           create_and_publish(
             creator,
             media_url || object_data["id"],
             e(object_data, "image", "type", nil),
             0,
             %{json_ld: object_data},
             #  TODO: boundary should be computed like for Posts
             boundary: boundary,
             to_circles: to_circles,
             publish_in: extra_opts[:publish_in],
             ap_object: ap_object
           ) do
      {:ok, activity}
    end
  end

  # handle Audio from Funkwhale, etc
  defp receive_object(
         creator,
         activity,
         %{data: %{"type" => audio_type, "url" => urls} = object_data} = ap_object,
         extra_opts
       )
       when is_in(audio_type, ["Audio", "PodcastEpisode"]) and
              (is_list(urls) or is_binary(urls) or is_map(urls)) do
    # debug(activity, "activity")
    debug(object_data, "Funkwhale audio")

    {boundary, to_circles} =
      Bonfire.Federate.ActivityPub.AdapterUtils.incoming_boundary_circles(activity, ap_object)
      |> debug("incoming_boundary_circles")

    with {media_url, size, media_type} <- extract_audio_url(urls),
         {:ok, activity} <-
           create_and_publish(
             creator,
             media_url || object_data["id"],
             media_type,
             size,
             %{json_ld: object_data},
             boundary: boundary,
             to_circles: to_circles,
             publish_in: extra_opts[:publish_in],
             ap_object: ap_object
           ) do
      {:ok, activity}
    end
  end

  defp receive_object(
         creator,
         activity,
         %{data: %{"type" => audio_type, "audio" => %{"url" => urls}}} = ap_object,
         extra_opts
       )
       when is_in(audio_type, ["Audio", "PodcastEpisode"]) and
              (is_list(urls) or is_binary(urls) or is_map(urls)) do
    receive_object(
      creator,
      activity,
      %{ap_object | data: Map.put(ap_object.data, "url", urls)},
      extra_opts
    )
  end

  # handle Video from Peertube
  defp receive_object(
         creator,
         activity,
         %{data: %{"type" => "Video", "url" => urls} = object_data} = ap_object,
         extra_opts
       )
       when is_list(urls) or is_binary(urls) or is_map(urls) do
    # debug(activity, "activity")
    debug(object_data, "PeerTube video")

    {boundary, to_circles} =
      Bonfire.Federate.ActivityPub.AdapterUtils.incoming_boundary_circles(activity, ap_object)
      |> debug("incoming_boundary_circles")

    # Find the highest quality video URL
    with {media_url, size, media_type} <- extract_best_video_url(urls),
         {:ok, activity} <-
           create_and_publish(
             creator,
             media_url || object_data["id"],
             media_type,
             size,
             %{json_ld: object_data},
             boundary: boundary,
             to_circles: to_circles,
             publish_in: extra_opts[:publish_in],
             ap_object: ap_object
           ) do
      {:ok, activity}
    end
  end

  # TODO for Bookwyrm, etc
  # def ap_receive_activity(_creator, activity, %{data: %{"some_other_media"=>%{"url"=> media_url}}} = object) do
  #   debug(activity, "activity")
  #   warn(object, "WIP")

  #   Bonfire.Files.maybe_fetch_and_save(
  #           user,
  #           e(summary, "url", "value", nil) || "https://orcid.org/#{e(summary, "path", nil)}",
  #           opts
  #           #  to upsert metadata
  #           |> Keyword.put_new(:update_existing, true)
  #           # to (re)publish the activity
  #           # |> Keyword.put_new(:update_existing, :force)
  #           |> Keyword.merge(
  #             id:
  #               DatesTimes.generate_ulid_if_past(
  #                 # e(summary, "publication-date", nil) ||
  #                 e(summary, "created-date", "value", nil)
  #               ),
  #             post_create_fn: fn current_user, media, opts ->
  #               Bonfire.Social.Objects.publish(
  #                 current_user,
  #                 :create,
  #                 media,
  #                 [boundary: "public"],
  #                 __MODULE__
  #               )
  #             end,
  #             extra: %{orcid: summary}
  #           )
  #         )
  # end

  defp receive_object(creator, activity, %{data: %{"type" => "Page"}} = object, extra_opts) do
    debug(activity, "activity")

    warn(
      object,
      "WIP: could not recognise a Lemmy style image in this Page, so save as Post (possibly with Media as attachment)"
    )

    maybe_apply(Bonfire.Posts, :ap_receive_activity, [creator, activity, object, extra_opts])
  end

  defp receive_object(creator, activity, object, extra_opts) do
    debug(activity, "activity")
    warn(object, "WIP: could not recognise media, so save as APActivities")

    maybe_apply(Bonfire.Social.APActivities, :ap_receive_activity, [
      creator,
      activity,
      object,
      extra_opts
    ])
  end

  def create_and_publish(
        creator,
        media_url,
        media_type,
        size,
        metadata,
        opts
      ) do
    # the id the adapter made for what it received, dated when it was published (`Incoming`, by `ActivityPub.Utils.published_at/2`), as a post gets it: without it the media is dated when it reached us, however old
    id = e(opts[:ap_object], :pointer_id, nil)

    # Find the highest quality video URL
    with {:ok, media} <-
           existing_or_insert(
             id,
             creator,
             media_url,
             %{id: id, media_type: media_type, size: size || 0},
             %{metadata: metadata, url: media_url}
           )
           |> debug("created"),
         {:ok, activity} <-
           publish(
             creator,
             media,
             opts
           ) do
      {:ok, activity}
    end
  end

  # One already made for what we received is the one to publish, rather than another: by the id the adapter made for it (a job run again after it inserted, before it published), else by its URL, as `maybe_fetch_and_save/3` finds a link it saved before (a copy made before items took that id has another)
  defp existing_or_insert(id, creator, media_url, attrs, extra) do
    with {:error, :not_found} <- if(id, do: one(id: id), else: {:error, :not_found}),
         {:error, :not_found} <- get_by_url(media_url) do
      insert(creator, media_url, attrs, extra)
    end
  end

  def publish(
        creator,
        media,
        opts
      ) do
    # the feeds an object is addressed to depend on where it comes from (`is_local?`), which reads its `:peered`
    media = repo().maybe_preload(media, :peered)

    with {:ok, activity} <-
           Bonfire.Social.Objects.publish(
             creator,
             :create,
             media,
             opts,
             __MODULE__
           )
           |> debug("published") do
      maybe_tag(creator, media, opts)

      {:ok, activity}
    end
  end

  # Media runs no epic, so `Bonfire.Tag.Acts.Tag` never sees it: without this, media carries no tags
  # and never reaches the feed of a group it was published in, unlike a post carrying the same file.
  # `maybe_tag/4` does both — it tags the object and auto-boosts whichever tags are categories, with
  # the same `:tag` permission check, and is meant to be called outside an epic.
  defp maybe_tag(creator, media, opts) do
    tags =
      List.wrap(opts[:tags]) ++
        List.wrap(opts[:publish_in] || opts[:context_id])

    # links the incoming AP object BEFORE tagging, because tagging is what auto-boosts a group, and that boost federates an `Announce` which resolves the boosted object through its AP object — see `Incoming.link_and_tag/5`
    Utils.maybe_apply(
      Bonfire.Federate.ActivityPub.Incoming,
      :link_and_tag,
      [opts[:ap_object], id(media), creator, tags],
      fallback_return: nil
    )
    |> debug("linked and tagged the media")
  end

  defp extract_audio_url(urls) do
    urls
    |> List.wrap()
    |> Enum.filter(fn url ->
      # Filter for direct audio links (excluding torrents, magnets and HLS fragments)
      # and Files.has_extension?(url, ".mp3") TODO: check file extension if we don't have a mime type
      is_binary(url) or
        (is_map(url) and
           String.starts_with?(url["mediaType"] || url["mimeType"] || "", "audio/"))
    end)
    |> List.first()
    |> case do
      # TODO: consolidate to using only mediaType or mimeType in AP Transformer
      %{"href" => href, "size" => size, "mediaType" => media_type}
      when is_binary(href) and is_integer(size) and is_binary(media_type) ->
        {href, size, media_type}

      %{"href" => href, "size" => size, "mimeType" => media_type}
      when is_binary(href) and is_integer(size) and is_binary(media_type) ->
        {href, size, media_type}

      %{"href" => href, "mediaType" => media_type}
      when is_binary(href) and is_binary(media_type) ->
        {href, 0, media_type}

      %{"href" => href, "mimeType" => media_type}
      when is_binary(href) and is_binary(media_type) ->
        {href, 0, media_type}

      %{"href" => href} when is_binary(href) ->
        # Default to mp3 if no media type specified?
        {href, 0, "audio/mp3"}

      href when is_binary(href) ->
        # Default to mp3 if no media type specified?
        {href, 0, "audio/mp3"}

      _ ->
        {nil, 0, nil}
    end
  end

  # Helper to extract the highest quality video URL, size and media type from PeerTube "url" array
  defp extract_best_video_url(urls) do
    urls = List.wrap(urls)

    # Newer PeerTube versions no longer list progressive `.mp4` files at the top
    # level: the top-level `url` only has the HTML watch page and the HLS master
    # playlist (`application/x-mpegURL`), and the actual `video/mp4` links live
    # inside that playlist entry's `tag` array. So consider both the top-level
    # entries AND any nested `tag` entries as candidates.
    nested = Enum.flat_map(urls, fn url -> List.wrap(is_map(url) && url["tag"]) end)

    (urls ++ nested)
    |> Enum.filter(fn url ->
      # Direct video links (mediaType video/*), or a bare string URL
      is_binary(url) or
        (is_map(url) &&
           String.starts_with?(url["mediaType"] || url["mimeType"] || "", "video/"))
    end)
    |> Enum.sort_by(fn url ->
      # Prefer progressive files over HLS fragments, then highest resolution.
      href = (is_map(url) && url["href"]) || url

      fragment? =
        is_binary(href) and String.contains?(href, ["-fragmented.mp4", "streaming-playlists"])

      {if(fragment?, do: 1, else: 0), -((is_map(url) && url["height"]) || 0)}
    end)
    |> List.first()
    |> case do
      # TODO: consolidate to using only mediaType or mimeType in AP Transformer
      %{"href" => href, "size" => size, "mediaType" => media_type}
      when is_binary(href) and is_integer(size) and is_binary(media_type) ->
        {href, size, media_type}

      %{"href" => href, "size" => size, "mimeType" => media_type}
      when is_binary(href) and is_integer(size) and is_binary(media_type) ->
        {href, size, media_type}

      %{"href" => href, "mediaType" => media_type}
      when is_binary(href) and is_binary(media_type) ->
        {href, 0, media_type}

      %{"href" => href, "mimeType" => media_type}
      when is_binary(href) and is_binary(media_type) ->
        {href, 0, media_type}

      %{"href" => href} when is_binary(href) ->
        # Default to mp4 if no media type specified
        {href, 0, "video/mp4"}

      href when is_binary(href) ->
        # Default to mp4 if no media type specified
        {href, 0, "video/mp4"}

      _ ->
        # No direct/nested video file: fall back to the HLS master playlist so
        # the video is still ingested with a usable (non-nil) media_type, instead
        # of failing the `media_type: can't be blank` changeset and leaving an
        # orphaned/untitled object (bonfire-app#1728 / #1774 / #1715).
        case find_hls_playlist(urls) do
          {href, media_type} when is_binary(href) -> {href, 0, media_type}
          _ -> {nil, 0, nil}
        end
    end
  end

  # Find the HLS master playlist (m3u8) link among the url entries, if any.
  defp find_hls_playlist(urls) do
    urls
    |> List.wrap()
    |> Enum.find_value(fn
      %{"href" => href, "mediaType" => "application/x-mpegURL"} when is_binary(href) ->
        {href, "application/x-mpegURL"}

      %{"href" => href, "mimeType" => "application/x-mpegURL"} when is_binary(href) ->
        {href, "application/x-mpegURL"}

      _ ->
        nil
    end)
  end

  # TODO: unused, looked up the size of the selected video among a list of url maps
  # Helper to find the size of the selected video
  # defp find_video_size(urls, selected_url) when is_list(urls) and is_binary(selected_url) do
  #   urls
  #   |> Enum.find(fn url -> url["href"] == selected_url end)
  #   |> case do
  #     %{"size" => size} when is_integer(size) -> size
  #     _ -> 0
  #   end
  # end

  def maybe_fetch_and_save(current_user, url, opts \\ [])

  def maybe_fetch_and_save(current_user, urls, opts) when is_list(urls) do
    # TODO: optimise by using Unfurl.apply_many instead? or use async_stream here
    urls
    |> Enum.map(&maybe_fetch_and_save(current_user, &1, opts))
  end

  def maybe_fetch_and_save(current_user, url, opts) when is_binary(url) do
    # `get_by_url/1` rather than `get_by_path/1`: the dedup has to catch the variants a URL arrives as (tracking params, trailing slash, a previously-recorded source url) BEFORE we unfurl, or a link that already came to us with its metadata gets fetched again when the same URL shows up in the post body.
    with {:error, :not_found} <- get_by_url(url) do
      do_maybe_fetch_and_save(current_user, url, opts)
    else
      {:ok, media} ->
        # already exists
        if opts[:update_existing] == :force do
          do_maybe_fetch_and_save(current_user, url, opts)
        else
          media
        end

      other ->
        error(other, "Could not check existing media")
        nil
    end
  end

  @doc "Fetches a URL's preview metadata (OpenGraph, oEmbed, or the AP object it serves) without saving anything. Unfurl gives up on a slow site after a few seconds."
  def unfurl(url, opts \\ []) do
    # Pass our AP-aware fetch function to unfurl so it runs in parallel with oembed
    pid = self()
    instance_meta = Bonfire.Common.TestInstanceRepo.get_parent_instance_meta()

    # `require_ok_status: true`: a page its origin does not serve (any status but 2xx) is a failed fetch, not a page to preview
    require_ok_status? = opts[:require_ok_status] == true

    opts =
      Keyword.put(opts, :fetch_html_fn, fn url, opts ->
        # Preserve multi-tenancy/context in spawned process
        Bonfire.Common.TestInstanceRepo.set_child_instance(pid, instance_meta)

        case ap_aware_fetch(url, opts) do
          {:ok, _body, status} when require_ok_status? and status not in 200..299 ->
            {:error, {:http_status, status}}

          {:ok, _body, status, _content_type}
          when require_ok_status? and status not in 200..299 ->
            {:error, {:http_status, status}}

          fetched ->
            fetched
        end
      end)

    if(opts[:fetch_fn], do: opts[:fetch_fn].(url, opts), else: Unfurl.unfurl(url, opts))
  catch
    e ->
      # workaround for badly-parsed webpages in non-UTF8 encodings
      error(e, "Could not fetch the URL preview")
  rescue
    e ->
      # a failed preview must never fail what asked for it; `err/2` raises in `:test`, so the underlying bug still fails the suite
      err(e, "Could not fetch the URL preview")
  end

  # a page with nothing to show whose URL ends in a file's extension (a server that sent no content type for a PDF) is that file
  defp with_file_content_type(url, %{} = meta) do
    with false <- preview_worth_saving?(meta),
         %URI{path: path} when is_binary(path) <- URI.parse(url),
         type when type not in [nil, "application/octet-stream", "text/html"] <-
           MIME.from_path(path) do
      meta |> Map.put(:content_type, type) |> Map.put_new(:status_code, 200)
    else
      _ -> meta
    end
  end

  defp do_maybe_fetch_and_save(current_user, url, opts) do
    unfurl(url, opts)
    |> case do
      {:ok, object} when is_struct(object) ->
        # eg. we got a quoted AP object
        object

      {:ok, %{} = meta} ->
        # a page that is one event is that event, quoted as an AP object is
        case maybe_apply(
               Bonfire.Gatherings.Import.WebPage,
               :event_from_link,
               [
                 current_user,
                 url,
                 meta
               ],
               fallback_return: nil
             ) do
          {:ok, event} when is_struct(event) -> event
          _ -> save_preview(current_user, url, meta, opts)
        end

      other ->
        error(other, "Could not fetch URL preview")
        nil
    end
  catch
    e ->
      # workaround for badly-parsed webpages in non-UTF8 encodings
      error(e, "Could not save the URL preview")
      nil
  rescue
    e ->
      # A failed URL preview must never fail the whole publish for a user (an exception from unfurl's favicon lookup was doing exactly that). `err/2` rather than `error/2` because it raises in `:test` and only logs in dev/prod — so the underlying bug still fails the suite instead of being silently swallowed.
      err(e, "Could not save the URL preview")
      nil
  end

  defp save_preview(current_user, url, meta, opts) do
    meta = with_file_content_type(url, meta)

    # a failed fetch (an error status, or a page with nothing to preview) is not saved: the link stays a plain link, and since a saved Media is the dedup key for its URL, the next post of it fetches it again
    if preview_worth_saving?(meta) do
      maybe_save(current_user, url, meta, opts)
    else
      warn(
        meta,
        "No URL preview saved, since the fetch got an error or nothing to preview for #{url}"
      )

      nil
    end
  end

  @doc """
  Whether a link preview's metadata has something to show: its page was served (2xx, or no status known), and it has a title (other than just a URL), a description, an image or an embed.

  Takes fresh unfurl output (atom keys) as well as stored metadata (string keys).
  """
  def preview_worth_saving?(%{} = meta) do
    # the metadata accessors read the string keys a Media has once stored
    meta = Enums.stringify_keys(meta, true)

    case meta["status_code"] do
      status when is_integer(status) and status not in 200..299 ->
        false

      # a link to a file (a PDF, an RTF) has no title or description to show, but is worth keeping as what it is
      _ ->
        file_content_type(meta) != nil or page_worth_saving?(meta)
    end
  end

  def preview_worth_saving?(_), do: false

  @doc "The content type of a link to a file (not a web page), from the metadata fetched for it, or nil."
  def file_content_type(meta) do
    case meta |> Enums.stringify_keys(true) |> e("content_type", nil) do
      type when is_binary(type) and type != "" ->
        if String.contains?(type, ["html", "xml"]), do: nil, else: type

      _ ->
        nil
    end
  end

  defp quote_link_label?(title),
    do: Regex.match?(~r/^\s*(RE:\s*)+(<a\s[^>]*>[^<]*<\/a>|\S+)\s*$/i, title)

  defp page_worth_saving?(meta) do
    title = media_label(meta)

    # `RE: <url>` is how a quote's Link is named (Mastodon, Friendica), once or twice, and the link may be an HTML anchor: nothing but the URL
    (not is_nil(title) and not quote_link_label?(title) and
       not Bonfire.Common.URIs.url_only?(String.replace(title, ~r/^\s*(RE:\s*)+/i, ""))) or
      not is_nil(
        description(meta) || metadata_image_url(%{metadata: meta}) ||
          og_video_url(meta) || twitter_player_url(meta) ||
          e(meta, "oembed", "html", nil)
      )
  end

  # Resolve a (possibly relative) canonical url against the original fetched url, so a relative `<link rel="canonical" href="/path">` becomes an absolute url instead of being stored host-less. Absolute canonical urls are returned unchanged.
  # The canonical becomes the dedup key, so junk ones are dropped (returning nil falls back to the source url): a value shared by many pages would collapse them all into one Media. Seen in prod: YouTube serving `href="undefined"` → every YouTube link showed the first video's preview.
  defp resolve_canonical_url(url, canonical) when is_binary(url) and is_binary(canonical) do
    canonical = String.trim(canonical)

    # only absolute http(s) or path-absolute (`/path`, `//host/path`) canonicals: a bare relative token like `undefined` or `[object Object]` is a leaked JS/template value, not a real canonical
    if String.starts_with?(canonical, "/") or String.match?(canonical, ~r{^https?://}i) do
      source = URI.parse(url)
      resolved = URI.merge(source, canonical)

      if valid_canonical?(resolved, source), do: to_string(resolved)
    end
  rescue
    _ -> nil
  end

  defp resolve_canonical_url(_url, _canonical), do: nil

  defp valid_canonical?(%URI{host: host} = canonical, source) when is_binary(host) and host != "",
    # a canonical pointing at the site root is an error/consent/bot-wall page, unless we fetched the root itself
    do: not root_path?(canonical) or root_path?(source)

  defp valid_canonical?(_canonical, _source), do: false

  defp root_path?(%URI{path: path, query: query}),
    do: path in [nil, "", "/"] and query in [nil, ""]

  def maybe_save(current_user, url, meta, opts \\ []) do
    # note: canonical url is only set if different from original url, so we only check each unique url once. We resolve it against the original url since sites sometimes serve a relative `<link rel="canonical">` (which would otherwise be stored host-less and later rendered as `http:///path`)
    # normalize away tracking params so `?utm=…`/`?fbclid=…` variants of one page collapse to one Media
    url = Bonfire.Common.URIs.strip_tracking_params(url)
    canonical_url = resolve_canonical_url(url, Map.get(meta, :canonical_url))

    # the canonical stays the primary `path` (the stable identity); the varying source url is recorded
    # in `metadata["urls"]` so `get_by_url/1` can find this Media by it (when it isn't the `path`)
    url_main_key = canonical_url || url

    with media_type <-
           if(opts[:type_fn],
             do: opts[:type_fn].(meta),
             else: Files.link_type(url, meta)
           ),
         # the metadata fetched from the url, which is all that may refresh a Media its caller can't modify
         fetched_meta <-
           meta
           |> Map.drop([:canonical_url])
           |> Enums.filter_empty(%{}),
         extra <- %{
           url: url,
           media_type: media_type,
           metadata:
             Enums.deep_merge(opts[:extra] || %{}, fetched_meta)
             # record the source url so `get_by_url/1` can find this Media by it, when it isn't already
             # the primary `path` (the canonical) — a jsonb list, appended on later dedup-hits
             |> maybe_put_source_url(url, url_main_key)
         },
         fetched_extra <- %{
           url: url,
           media_type: media_type,
           metadata: maybe_put_source_url(fetched_meta, url, url_main_key)
         },
         # dedup by the canonical `path` (unchanged); a repeat/variant resolving the same canonical
         # reuses this Media (and gets its url added to the list in the dedup-hit branch below)
         {{:error, :not_found}, _} <-
           {get_by_path(
              if(opts[:update_existing] == :force, do: url_main_key, else: canonical_url)
            ), {extra, fetched_extra}},
         {:ok, media} <-
           insert(
             current_user,
             url_main_key,
             %{id: opts[:id], media_type: media_type, size: 0},
             extra
           ) do
      # |> debug
      if is_function(opts[:post_create_fn], 3) do
        opts[:post_create_fn].(current_user, media, opts)
        |> debug()
      else
        media
      end
    else
      {{:ok, media}, {extra, fetched_extra}} ->
        # dedup-hit (same canonical): also record this source url on the existing Media, so a later
        # lookup by it (another variant of the same article) finds it directly
        media = append_source_url(current_user, media, url)

        if opts[:update_existing] do
          media = from_ok(refresh_existing(current_user, media, extra, fetched_extra, opts))

          if opts[:update_existing] == :force and is_function(opts[:post_create_fn], 3) do
            opts[:post_create_fn].(current_user, media, opts)
            |> debug()
          else
            media
          end
        else
          media
        end

      other ->
        error(other)
        nil
    end
  catch
    e ->
      # workaround for badly-parsed webpages in non-UTF8 encodings
      error(e, "Could not save the URL preview")
      nil
  rescue
    e ->
      error(e, "Could not save the URL preview")
      nil
  end

  # On a dedup-hit, the caller's `extra` data (opts[:extra]) is written only if the caller may modify the Media (checked once, by `update/4`); otherwise only the metadata fetched from the url refreshes it (merged over what is stored, so the owner's own data stays), since that is derived data, not something the caller chose.
  defp refresh_existing(current_user, media, extra, fetched_extra, opts) do
    cond do
      opts[:extra] in [nil, %{}] ->
        update(current_user, media, fetched_extra, skip_boundary_check: true)

      true ->
        case update(current_user, media, extra) do
          {:error, :unauthorized} ->
            update(
              current_user,
              media,
              Map.update!(fetched_extra, :metadata, &Enums.deep_merge(media.metadata || %{}, &1)),
              skip_boundary_check: true
            )

          other ->
            other
        end
    end
  end

  # record the source url in metadata["urls"] as a lookup key, unless it's already the primary `path`.
  # the entry is slash-normalized (the list is only a lookup index) so `/post` and `/post/` collapse, while the identity `path` stays exact
  defp maybe_put_source_url(metadata, url, path) when is_binary(url) do
    source = Bonfire.Common.URIs.strip_trailing_slash(url)

    if source == path do
      metadata
    else
      Map.update(metadata, :urls, [source], fn urls -> Enum.uniq([source | List.wrap(urls)]) end)
    end
  end

  defp maybe_put_source_url(metadata, _url, _path), do: metadata

  @doc "On a dedup hit, adds this (slash-normalized) source url to the existing Media's `metadata[\"urls\"]`, where `get_by_url/2` finds it. The url is recorded only because fetching it resolved to this Media (a lookup index, derived data), so any caller may add it: the write skips the boundary check."
  def append_source_url(current_user, %Media{} = media, url) when is_binary(url) do
    source = Bonfire.Common.URIs.strip_trailing_slash(url)
    urls = e(media.metadata, "urls", []) |> List.wrap()

    if source == media.path or source in urls do
      media
    else
      case update(
             current_user,
             media,
             %{metadata: Map.put(media.metadata || %{}, "urls", [source | urls])},
             skip_boundary_check: true
           ) do
        {:ok, updated} -> updated
        _ -> media
      end
    end
  end

  def append_source_url(_current_user, media, _url), do: media

  @doc """
  Finds a Media by a url, matching either the primary `path` (the canonical) or a source url recorded
  in `metadata["urls"]`. Tracking params are stripped first, to match how the url was stored.

  Lookup order (exact identity first, so a genuinely-distinct page always wins its own anchor and the
  slash fallback only fires when the exact form has no anchor of its own):
    1. `get_by_path(url)` — exact match on the stored canonical `path`
    2. `get_by_path(strip_trailing_slash(url))` — catches a `/post`-canonical from a `/post/` lookup
    3. `get_by_source_url(strip_trailing_slash(url))` — the slash-normalized `metadata["urls"]` index
  """
  def get_by_url(url, module \\ nil)

  def get_by_url(url, module) when is_binary(url) do
    case local_upload_path(url) do
      # a local upload, by the URL it's served at here (`/files/redir/<storage>/<path>`, see `Bonfire.Files.inline_url/1`): its `path` is stored with a leading `/`. A file in another configured storage (eg. an imported site's), whose `path` is elsewhere, isn't found this way.
      path when is_binary(path) ->
        with {:error, _} <- get_reusable_by_path("/" <> path, module),
             do: get_reusable_by_path(path, module)

      nil ->
        url = Bonfire.Common.URIs.strip_tracking_params(url)
        stripped = Bonfire.Common.URIs.strip_trailing_slash(url)

        with {:error, _} <- get_reusable_by_path(url, module),
             {:error, _} <- maybe_get_by_stripped_path(stripped, url, module) do
          get_by_source_url(stripped, module)
        end
    end
  end

  def get_by_url(_, _), do: {:error, :not_found}

  @doc """
  Whether `media` can stand for a file that the definition `module` would store: nothing is stored on it (a link to the origin, whose file a job may still store), what is stored was made by that definition (`metadata["module"]`), the definition's versions were added to it, or it has a `max` file to make them from (`Bonfire.Files.AddedVersions.add/2` adds them when the row is used). With no definition (`nil`: it is chosen after the download, from the bytes) any row can.
  """
  def reusable?(%Media{}, nil), do: true
  def reusable?(%Media{file: nil}, _module), do: true

  # what is stored was made by that definition, or the row has a `max` that the definition's versions can be made from (`Bonfire.Files.AddedVersions`)
  def reusable?(%Media{metadata: %{} = metadata} = media, module) when is_atom(module),
    do:
      Map.get(metadata, "module") == Atom.to_string(module) or
        Bonfire.Files.AddedVersions.has_definition?(media, module) or
        Bonfire.Files.AddedVersions.can_add?(media)

  def reusable?(_media, _module), do: false

  defp get_reusable_by_path(path, module) do
    with {:ok, media} <- get_by_path(path),
         true <- reusable?(media, module) do
      {:ok, media}
    else
      _ -> {:error, :not_found}
    end
  end

  # the stored `path` of a local upload, from its URL on this instance (or relative to it); nil for any other URL
  defp local_upload_path(url) do
    with %URI{host: host, path: "/files/redir/" <> _ = path} <- URI.parse(url),
         true <- is_nil(host) or host == URI.parse(Bonfire.Common.URIs.base_url()).host,
         [_, stored] <- Regex.run(~r{^/files/redir/[^/]+/(.+)$}, path) do
      URI.decode(stored)
    else
      _ -> nil
    end
  end

  # only worth a second path query when the slash-stripped form differs from the exact one
  defp maybe_get_by_stripped_path(stripped, url, module) when stripped != url,
    do: get_reusable_by_path(stripped, module)

  defp maybe_get_by_stripped_path(_stripped, _url, _module), do: {:error, :not_found}

  defp get_by_source_url(url, module) do
    import Ecto.Query

    # no `limit` here, on purpose: with a `limit` (even over a subquery with `offset: 0`) Postgres expects a match within the first few rows and picks a sequential scan, which for a url nobody has posted before (no match at all) reads and unpacks every row's metadata and made link previews time out on a large table. Without it the `metadata -> 'urls'` GIN index is used. A url is recorded on one Media per definition that stored it, so this fetches 0 or a few rows, and the first that `reusable?/2` accepts is taken here
    from(m in Media,
      where: fragment("? -> 'urls' \\? ?", m.metadata, ^url) and is_nil(m.deleted_at)
    )
    |> repo().all()
    |> Enum.find(&reusable?(&1, module))
    |> case do
      %Media{} = media -> {:ok, media}
      _ -> {:error, :not_found}
    end
  end

  @doc "The live Media with a stored file whose original upload had this hash (see `Bonfire.Files.OriginalHash`) (whatever definition made it), as `{:ok, media}`, else `{:error, :not_found}`. Rows from before hashes were recorded are not found."
  def get_by_original_hash(hash) when is_binary(hash) do
    import Ecto.Query

    # no `limit` or `order_by`, on purpose (as `get_by_source_url/1`): either can make Postgres plan a scan of the primary key or the table instead of the `bonfire_files_media_original_hash_index`. A reusing row does not carry the hash, so a hash is on one row and the first is taken here
    from(m in Media,
      where:
        fragment("?->>'original_hash' = ?", m.metadata, ^hash) and is_nil(m.deleted_at) and
          not is_nil(m.file)
    )
    |> repo().all()
    |> case do
      [%Media{} = media | _] -> {:ok, media}
      _ -> {:error, :not_found}
    end
  end

  def get_by_original_hash(_), do: {:error, :not_found}

  @doc "Whether another live Media (not soft-deleted) holds the same stored file as `media`: the same storage and locator id, which the `bonfire_files_media_file_index` covers. Deleting the file of one of them would break the other."
  def stored_file_shared?(%Media{
        id: media_id,
        file: %Entrepot.Locator{id: file_id, storage: storage}
      })
      when is_binary(file_id) do
    import Ecto.Query
    # how the locator is dumped to the `file` column: the storage module as its string
    storage_name = to_string(storage)

    repo().exists?(
      from(m in Media,
        where:
          m.id != ^media_id and
            fragment("?->>'storage' = ?", m.file, ^storage_name) and
            fragment("?->>'id' = ?", m.file, ^file_id) and not is_nil(m.file) and
            is_nil(m.deleted_at)
      )
    )
  end

  def stored_file_shared?(_), do: false

  @doc """
  The Media any of `urls` names, as their `path` or among the URLs recorded in their `metadata["urls"]` (eg. every size of an imported upload), in one query using both indexes. No normalising: give each form to match (eg. both schemes).
  """
  def many_by_urls(urls) when is_list(urls) and urls != [] do
    import Ecto.Query

    urls = Enum.uniq(urls)

    # planned on its own, as in `get_by_source_url/1`, so the `metadata -> 'urls'` GIN index is used
    matching =
      from(m in Media,
        where:
          (m.path in ^urls or
             fragment("? -> 'urls' \\?| ?", m.metadata, type(^urls, {:array, :string}))) and
            is_nil(m.deleted_at),
        offset: 0
      )

    repo().all(from(m in subquery(matching)))
  end

  def many_by_urls(_), do: []

  def get_or_add_media_by_uri(current_user, uri, to_boundary \\ nil, to_circles \\ [], opts \\ [])

  def get_or_add_media_by_uri(current_user, uri, to_boundary, to_circles, opts)
      when is_binary(current_user) do
    # by_username/1 resolves a username or id and returns `{:ok, user}`, so match the tuple.
    case Bonfire.Me.Users.by_username(current_user) do
      {:ok, %{} = current_user} ->
        get_or_add_media_by_uri(current_user, uri, to_boundary, to_circles, opts)

      _ ->
        error(l("Saving a media requires a creator"))
    end
  end

  def get_or_add_media_by_uri(%{} = current_user, uri, to_boundary, to_circles, opts) do
    opts =
      opts
      |> maybe_add_post_create_fn(
        current_user,
        to_boundary,
        to_circles
      )

    case maybe_fetch_and_save(current_user, uri, opts) do
      %Media{} = media ->
        {:ok, media}

      {:ok, media} ->
        {:ok, media}

      {:error, reason} ->
        {:error, reason}

      nil ->
        error(uri, l("Could not fetch or save media from URI"))

      other ->
        error(other, "Unexpected return from maybe_fetch_and_save")
        {:error, l("Could not process media URI")}
    end
  end

  def get_or_add_media_by_uri(_current_user, _uri, _to_boundary, _to_circles, _opts) do
    error(l("Saving a media requires a creator"))
  end

  # Helper to add post_create_fn if to_boundary or to_circles is provided
  defp maybe_add_post_create_fn(opts, _current_user, to_boundary, to_circles)
       when is_binary(to_boundary) or (is_list(to_circles) and to_circles != []) do
    Keyword.put(opts, :post_create_fn, fn user, media, _opts ->
      publish_opts =
        []
        |> Keyword.put(:to_circles, to_circles)
        |> maybe_add_boundary(to_boundary)

      publish(user, media, publish_opts)
      |> info("media published")

      # return media instead of post
      media
    end)
  end

  defp maybe_add_post_create_fn(opts, _current_user, _to_boundary, _to_circles), do: opts

  # Helper to add boundary if provided
  def maybe_add_boundary(opts, boundary) when is_binary(boundary) do
    Keyword.put(opts, :boundary, boundary)
  end

  def maybe_add_boundary(opts, _), do: opts

  @doc """
  Replaces the standard `Unfurl.Fetcher.fetch/2` so that AP objects are detected (and reused) in the same request that would otherwise just fetch HTML.

  Falls back to a plain HTTP fetch when the AP path is unavailable — federation disabled, remote isn't an AP server, or the request errored before any HTTP call — otherwise unfurling regular web pages would be impossible on instances with federation off.
  """
  def ap_aware_fetch(url, opts \\ []) do
    case maybe_apply(
           Bonfire.Federate.ActivityPub.AdapterUtils,
           :get_or_fetch_and_create_by_uri,
           [url, opts ++ [return_html_as_fallback: true, repo: Bonfire.Common.Config.repo()]],
           fallback_return: nil
         )
         |> debug("fetched using AP within Unfurl") do
      {:ok, %{status: status_code} = response} ->
        {:ok, Unfurl.Fetcher.decode_body(response), status_code,
         Unfurl.Fetcher.content_type(response)}

      {:ok, object} when is_struct(object) ->
        {:ok, object, 200}

      # refused by the instance's block/allow lists or the SSRF guard, so fetching it as a plain web page instead would get around them
      {:error, reason} = refused when reason == :not_allowed or elem(reason, 0) == :ssrf ->
        refused

      other ->
        debug(other, "AP fetch unavailable, falling back to plain HTTP fetch for unfurl")
        Unfurl.Fetcher.fetch_response(url, opts)
    end
  end
end
