# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files do
  @moduledoc """
  #{"./README.md" |> File.stream!() |> Enum.drop(1) |> Enum.join()}

  This module contains general functions for handling files, and also an Ecto schema which is a multimixin for storing one or more media attached to a Pointable object.

  An uploader definition must be provided for each upload, or will be automatically chosen based on the file type.

  A few definitions exist as defaults inside of this namespace, but you can also define
  your own - a `Bonfire.Files.Definition` defines its versions, `transform/2`, `async/0` and `filename/2`,
  and the `allowed_media_types/0` and `max_file_size/0` callbacks,
  with which you need to define what media types are accepted for these types of uploads.
  (You can also return `:all` to accept all media types).

  To use the uploader:

      iex> {:ok, media} = Bonfire.Files.upload(MyUploader, creator_or_context, %{path: "./150.png"})
      iex> media.media_type
    "image/png"
      iex> Bonfire.Files.remote_url(MyUploader, media)
    "/uploads/my/01F3AY6JV30G06BY4DR9BTW5EH"
  """

  use Needle.Mixin,
    otp_app: :bonfire_files,
    source: "bonfire_files"

  use Bonfire.Common.E
  use Bonfire.Common.Config
  use Bonfire.Common.Localise
  import Bonfire.Common.Config, only: [repo: 0]
  use Arrows
  import Untangle

  alias Bonfire.Files

  alias Bonfire.Files.LegacyWaffleHelpers
  alias Bonfire.Files.Media

  alias Bonfire.Common.Utils
  # alias Needle.Pointer
  alias Ecto.Changeset
  alias Bonfire.Common
  alias Common.Types
  alias Common.Enums

  mixin_schema do
    belongs_to(:media, Media, primary_key: true)
    # whether this media is the cover image of the object (null means not)
    field(:primary_image, :boolean)
  end

  @cast [:id, :media_id, :primary_image]
  @required [:media_id]

  @entrepot_storage_map %{
    "s3" => Entrepot.Storages.S3,
    "local" => Entrepot.Storages.Disk
  }

  @entrepot_storage_keys Map.keys(@entrepot_storage_map)

  @doc """
  Attempt to store a file, returning an upload, for any parent item that
  participates in the meta abstraction, providing the user/context of
  the upload.

  `attrs[:metadata]` may flag the file as a cover image with `"primary_image"` (or `:primary_image`), set to `true` or `"true"`. The flag is not stored in the metadata: the Media returned (a new row, or the earlier row of the same creator for the same bytes) has its virtual `primary_image` field set to `true`, and `Bonfire.Files.Acts.AttachMedia.cast/2` copies it into the link row of the object the media is attached to. Limits: the flag lives on the returned struct only, so an upload of the same file without it, or a load of the media from the database, has `primary_image` nil; to read the flag of an object's media use `media_preloader/0`.
  """
  def upload(module, creator_or_context, file, attrs \\ %{}, opts \\ [])

  def upload(module, context, files, attrs, opts)
      when is_list(files) do
    Enum.map(files, fn
      %{"href" => file} -> upload(module, context, file, attrs, opts)
      file -> upload(module, context, file, attrs, opts)
    end)
  end

  def upload(module, context, file, attrs, opts) do
    {primary_image?, attrs} = pop_primary_image(attrs)

    case do_upload(module, context, file, attrs, opts) do
      {:ok, %Media{} = media} -> {:ok, %{media | primary_image: if(primary_image?, do: true)}}
      other -> other
    end
  end

  defp pop_primary_image(%{metadata: %{} = metadata} = attrs) do
    {flag, metadata} = Map.split(metadata, ["primary_image", :primary_image])

    {Enum.any?(flag, fn {_key, value} -> value in [true, "true"] end),
     %{attrs | metadata: metadata}}
  end

  defp pop_primary_image(attrs), do: {false, attrs}

  defp do_upload(module, context, "http" <> _ = url, attrs, opts) do
    # Check if this URL already exists as media to avoid duplicates
    # a row is reused when the definition made it, nothing is stored on it, or the definition's versions can be added to it: see `Media.reusable?/2`
    case Bonfire.Files.Media.get_by_url(url, module) do
      {:ok, existing_media} ->
        # URL already exists, return existing media unless force update is requested
        if opts[:update_existing] == :force do
          upload_or_add_url(module, context, url, attrs, opts)
        else
          Bonfire.Files.AddedVersions.add(existing_media, module)
        end

      {:error, :not_found} ->
        # URL doesn't exist, proceed
        upload_or_add_url(module, context, url, attrs, opts)
    end
  end

  defp do_upload(module, context, file, attrs, opts),
    do: maybe_do_upload(module, context, file, attrs, opts)

  defp upload_or_add_url(module, context, url, attrs, opts) do
    # in the test env the URL is only stored, unless `skip_fetching_remote: false` is passed to really download it
    if opts[:skip_fetching_remote] == true or
         (opts[:skip_fetching_remote] != false and Bonfire.Common.Config.env() == :test) do
      debug("Files - skip file handling and just insert url or path in DB")

      insert(
        context,
        url,
        %{size: 0, media_type: attrs[:media_type] || "remote"},
        attrs
        |> Map.put(:url, url)
      )
    else
      download_and_upload(module, context, url, attrs, opts)
    end
  end

  # the file is fetched through `Bonfire.Common.HTTP`, which refuses a private or loopback host (unless allowlisted in `:ssrf_allow_hosts`) on every hop, and caps the body size. Waffle then only ever gets a local file, and never fetches a remote URL itself.
  defp download_and_upload(module, context, url, attrs, opts) do
    case download_to_tmp(url, module) do
      {:ok, tmp_path} ->
        try do
          maybe_do_upload(module, context, tmp_path, put_source_url(attrs, url), opts)
        after
          File.rm(tmp_path)
        end

      # a refusal made on the way (the type, the size, the pixels of an image) is what the person is told, not that the URL cannot be fetched
      {:error, %Bonfire.Fail{}} = refusal ->
        refusal

      {:error, message} = refusal when is_binary(message) ->
        refusal

      {:error, reason} ->
        error(reason, l("This URL cannot be fetched."))
    end
  end

  # TODO: expiring signed URLs for local files, shared with the RMS signed path
  @doc """
  Stores the file of a remote attachment on its own row: a row made as a link to its origin (`path` is the `http` URL, nothing stored) gets the downloaded and processed file, and keeps its id, so everything that points at the row shows the stored copy.

  The definition is the one the declared `media_type` gives, as when the row was made. A size the attachment declared (`metadata["size"]`) over that definition's limit is refused before any request, and the location of the file is not checked. Returns `{:ok, media}`, or `{:error, reason}` with the row as it was.
  """
  def cache_remote(media, opts \\ [])

  def cache_remote(%Media{file: file} = media, _opts) when not is_nil(file), do: {:ok, media}

  def cache_remote(%Media{path: "http" <> _ = url} = media, opts) do
    with module when is_atom(module) and not is_nil(module) <-
           definition_module(%{media_type: media.media_type}),
         :ok <-
           Files.RemoteChecks.check_declared_size(
             e(media.metadata, "size", nil),
             Files.RemoteChecks.max_file_size(module)
           ) do
      download_and_upload(
        module,
        media.creator_id,
        url,
        %{client_name: url, fill: media},
        [skip_location_check: true] ++ opts
      )
    else
      {:error, _} = refusal -> refusal
      other -> error(other, "No definition for this media type")
    end
  end

  def cache_remote(other, _opts), do: error(other, "Not a link to a remote file")

  # a downloaded file's `path` is its storage locator, so the URL it came from is recorded in `metadata["urls"]` (as for link previews), where `Media.get_by_url/1` finds it
  defp put_source_url(attrs, url) do
    source =
      url
      |> Bonfire.Common.URIs.strip_tracking_params()
      |> Bonfire.Common.URIs.strip_trailing_slash()

    metadata = Map.get(attrs, :metadata) || %{}

    Map.put(
      attrs,
      :metadata,
      Map.update(metadata, :urls, [source], &Enum.uniq([source | List.wrap(&1)]))
    )
  end

  # the temp file keeps the extension of the URL's path, which the stored file's extension comes from
  defp download_to_tmp(url, definition) do
    tmp_path =
      Path.join(
        System.tmp_dir!(),
        "bonfire_url_upload_#{Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)}#{file_extension(url)}"
      )

    Bonfire.Files.UriFetcher.fetch_to_file(URI.parse(url), tmp_path, definition)
  end

  defp maybe_do_upload(module, context, %{path: upload_filename}, attrs, opts)
       when is_binary(upload_filename),
       do: maybe_do_upload(module, context, upload_filename, attrs, opts)

  defp maybe_do_upload(module, context, %{filename: upload_filename}, attrs, opts)
       when is_binary(upload_filename),
       do: maybe_do_upload(module, context, upload_filename, attrs, opts)

  defp maybe_do_upload(module, context, upload_filename, attrs, opts)
       when is_binary(upload_filename) do
    opts = Utils.to_options(opts)
    debug(attrs, "uploads attrs")
    debug(upload_filename, "upload_filename")
    # a row to fill (`cache_remote/2`) keeps its own id, which names the stored file
    id = e(attrs, :fill, :id, nil) || Needle.UID.generate(Bonfire.Files.Media)

    client_extension = file_extension(e(attrs, :client_name, nil) || upload_filename)

    with {:ok, tmp_path} <-
           maybe_move(opts[:move_original], upload_filename, "#{id}#{client_extension}"),
         {:ok, file} <- init_file(tmp_path),
         {:ok, file_info} <- extract_metadata(file),
         # the original's bytes, before any transformation: `Media.insert/4` merges this into the metadata
         {:ok, original_hash} <- Bonfire.Files.OriginalHash.of_file(file.path),
         file_info <- Map.put(file_info, :original_hash, original_hash),
         # stored under the extension of the type found in the bytes: the tools that transform the file pick their output format from it, and the client's name can claim any type
         final_filename <- "#{id}#{stored_extension(file_info, client_extension)}",
         :ok <- check_pixel_cap(file_info, file.path),
         module when is_atom(module) and not is_nil(module) <-
           module || definition_module(module, file_info),
         upload_source <- %Plug.Upload{
           filename: final_filename,
           path: file.path,
           content_type: Map.get(file_info, :media_type)
         },
         # TODO: fully deprecate old Waffle based upload (for now we pass through it do apply validation and transformations)
         {:ok, new_paths} <-
           prepare_or_reuse(
             module,
             upload_source,
             %{
               creator_id: context_id(context),
               file_info: file_info,
               client_name: e(attrs, :client_name, nil),
               # the upload option that asks an image definition for a stricter metadata check than the instance setting (see `Bonfire.Files.ServingSize.metadata_check/0`)
               metadata_check: opts[:metadata_check],
               # a row to fill keeps its own id (see `cache_remote/2`), so it is never replaced by an earlier row
               fill_id: e(attrs, :fill, :id, nil)
             },
             opts
           ),
         # whatever the transformations left of the file (nothing for a PDF, or a video or GIF with no tool to strip it) must carry no location. A reused file passed this when it was stored
         # `skip_location_check: true` (the local cache of remote media: the file is not the user's own upload) stores what the transformations left
         :ok <-
           if(opts[:skip_location_check] == true,
             do: :ok,
             else: refuse_location_metadata_unless_reused(new_paths, file.path)
           ) do
      insert_upload(context, file, file_info, attrs, id, module, new_paths)
    else
      # a version that failed: a refusal made by its transformation, or what it failed with (a missing tool, a tool's error, a timeout)
      {:error, [{version, reason} | _]} ->
        {:error,
         version_failure(
           reason,
           e(attrs, :client_name, nil) || Path.basename(upload_filename),
           version
         )}

      {:error, [error]} ->
        error(error)

      other ->
        error(other)
    end
  end

  # a file of the same original bytes is already stored, by the definition or by another one whose versions can be added (see `Media.reusable?/2`): once the upload passes the definition's validation, the transformations and the storage write are skipped. The same creator gets that row back, another creator a new Media holding the stored file. `update_existing: :force` stores again
  defp prepare_or_reuse(module, upload_source, scope, opts) do
    with true <- opts[:update_existing] != :force,
         hash when is_binary(hash) <- e(scope, :file_info, :original_hash, nil),
         {:ok, %Media{file: %Entrepot.Locator{}} = found} <- Media.get_by_original_hash(hash),
         true <- Media.reusable?(found, module) do
      case module.validate({upload_source, scope}) do
        valid when valid in [true, :ok] -> reuse(found, module, scope)
        {:error, message} -> error(message)
        _ -> error(:invalid_file)
      end
    else
      # nothing to reuse
      _ ->
        # TODO: fully deprecate old Waffle based upload (for now we pass through it do apply validation and transformations)
        module.prepare({upload_source, scope})
        |> debug("prepared")
    end
  end

  # the definition's versions are added to the stored file first (every row that holds it lists them), so a new row copies the locator with them
  defp reuse(%Media{} = found, module, scope) do
    with {:ok, found} <- Bonfire.Files.AddedVersions.add(found, module) do
      if found.creator_id == e(scope, :creator_id, nil) and is_nil(e(scope, :fill_id, nil)),
        do: {:ok, {:existing, found}},
        else: {:ok, {:reused, found}}
    end
  end

  defp refuse_location_metadata_unless_reused({kind, _media}, _source_path)
       when kind in [:reused, :existing],
       do: :ok

  defp refuse_location_metadata_unless_reused(new_paths, source_path),
    do: refuse_location_metadata(new_paths, source_path)

  # the Media holds the stored file of the earlier upload. The hash stays on that one's row, so a hash has one row and its lookup needs no `limit`
  # the same creator uploaded these bytes before: the row is theirs already. A URL this upload came from is recorded on it, so fetching that URL again finds the row without downloading
  defp insert_upload(
         context,
         _file,
         _file_info,
         attrs,
         _id,
         _module,
         {:existing, %Media{} = found}
       ) do
    creator =
      case context do
        {creator, _object} -> creator
        creator -> creator
      end

    {:ok,
     attrs
     |> e(:metadata, :urls, [])
     |> List.wrap()
     |> Enum.reduce(found, &Media.append_source_url(creator, &2, &1))}
  end

  defp insert_upload(context, file, file_info, attrs, id, module, {:reused, %Media{} = found}) do
    insert(
      context,
      %{file | path: found.path},
      file_info
      |> Map.delete(:original_hash)
      # the definition that made the stored file, whatever the one this upload is for
      |> Map.put(:module, media_module(found) || module)
      # what was stored, which the transformations changed from what was uploaded
      |> Map.merge(%{size: found.size, media_type: found.media_type}),
      attrs
      |> Map.put(:id, id)
      |> Map.put(:file, found.file)
    )
  end

  defp insert_upload(context, file, file_info, attrs, id, module, new_paths) do
    insert(
      context,
      %{file | path: new_paths.files[:default][:path]},
      # file,
      file_info
      |> Map.put(:module, module)
      |> converted_file_info(new_paths.files[:default]),
      # |> Enums.maybe_put(:preview, if File.exists?()),
      attrs
      |> Map.put(:id, id)
      |> Map.put(:file, new_paths)
    )
  end

  # a HEIC, HEIF or AVIF image is converted to WebP on upload (see `Bonfire.Files.MediaEdit.heif_to_webp/4`): what is recorded is the WebP stored, not the file uploaded. Any other upload records the size of the stored file too, as the transformations (resize, stripping metadata) change it
  defp converted_file_info(%{media_type: media_type} = file_info, %{path: path})
       when is_binary(path) and is_binary(media_type) do
    with true <- Map.has_key?(Bonfire.Files.MimeTypes.heif_media(), media_type),
         ".webp" <- Path.extname(path),
         {:ok, %{size: size}} <- File.stat(path) do
      %{file_info | media_type: "image/webp", size: size}
    else
      _ -> stored_file_info(file_info, path)
    end
  end

  defp converted_file_info(file_info, path), do: stored_file_info(file_info, path)

  defp stored_file_info(file_info, path) when is_binary(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> Map.put(file_info, :size, size)
      _ -> file_info
    end
  end

  defp stored_file_info(file_info, _path), do: file_info

  # the client's extension stays where it is one of the detected type's (`.jpeg` for a JPEG) or where the type has no extension listed; else the type's own
  defp stored_extension(file_info, client_extension) do
    media_type = e(file_info, :media_type, nil)

    cond do
      Bonfire.Files.MimeTypes.extension_of_type?(media_type, client_extension) ->
        client_extension

      ext = Bonfire.Files.MimeTypes.canonical_extension(media_type) ->
        ".#{ext}"

      true ->
        client_extension
    end
  end

  # refuses the upload when any version still has the location it was made at, and removes the versions made for it (not the file uploaded)
  defp refuse_location_metadata(%{} = versions, source_path) do
    paths =
      versions.files
      |> Map.values()
      |> Enum.flat_map(fn
        %{path: path} when is_binary(path) -> [path]
        _ -> []
      end)
      |> Enum.uniq()

    if found = Enum.find_value(paths, &Bonfire.Files.LocationMetadata.find/1) do
      debug(found, "refusing an upload that still has its location")
      Enum.each(paths -- [source_path], &File.rm/1)

      {:error,
       %Bonfire.Fail{
         code: :location_metadata,
         message:
           l(
             "This file contains location data (the place where it was made). Please clean the file of its location data and upload it again, or remove it."
           ),
         status: 422
       }}
    else
      :ok
    end
  end

  @doc "Refuses an image that declares more pixels than `:max_image_megapixels` allows: it can declare far more than its file size suggests, and the thumbnailers allocate for all of them."
  def check_pixel_cap(%{media_type: "image/" <> _}, path) do
    max_pixels =
      Config.declare_and_get(
        [
          category: :upload_limits,
          order: 3,
          name: l("Maximum size of uploaded images"),
          unit: l("megapixels"),
          description:
            l("An image that declares more pixels than this is refused before it is decoded."),
          scopes: [:instance],
          access: [read: :edit],
          type: :integer,
          min: 1
        ],
        [:bonfire_files, :max_image_megapixels],
        100,
        default_from_env: "UPLOAD_LIMIT_IMAGE_MEGAPIXELS"
      ) * 1_000_000

    case Bonfire.Files.MediaEdit.declared_pixels(path) do
      pixels when is_integer(pixels) and pixels > max_pixels ->
        {:error, l("This image has too many pixels.")}

      _ ->
        :ok
    end
  end

  def check_pixel_cap(_file_info, _path), do: :ok

  def validate(%{file_info: %{} = file_info}, allowed_media_types, max_file_size),
    do: validate(file_info, allowed_media_types, max_file_size)

  def validate(%{media_type: media_type, size: size}, allowed_media_types, max_file_size) do
    # debug(allowed_media_types, "validate_with")
    case {allowed_media_types, max_file_size} |> debug("validate_with") do
      {_, max_file_size} when size > max_file_size ->
        {:error, file_too_large(max_file_size)}

      {:all, _} ->
        :ok

      {types, _} ->
        if Enum.member?(types, media_type) do
          :ok
        else
          {:error, file_type_not_allowed(media_type)}
        end
    end

    # |> debug("validated #{inspect media_type}?")
  end

  # a file already published elsewhere and stored here by `store_at/3`: its type is checked as an upload's, its size isn't, since the instance's limit is for what people upload. Only `store_at/3` builds this scope, uploads never do
  def validate(
        {_file, %{file_info: %{} = file_info, skip_size_limit: true}},
        allowed_media_types,
        _max_file_size
      ) do
    validate(file_info, allowed_media_types, :all)
  end

  def validate({_file, %{file_info: %{} = file_info}}, allowed_media_types, max_file_size) do
    validate(file_info, allowed_media_types, max_file_size)
  end

  def validate({%{path: path}, _}, allowed_media_types, max_file_size) when is_binary(path) do
    extract_metadata(path)
    ~> validate(allowed_media_types, max_file_size)
  end

  def validate({path, _}, allowed_media_types, max_file_size) when is_binary(path) do
    extract_metadata(path)
    ~> validate(allowed_media_types, max_file_size)
  end

  def validate(other, _, _) do
    error(other, "File info not available so file type and/or size could not be validated")
  end

  # what a version's transformation failed with: a refusal it made is passed on as it is, and anything else (a missing tool, a tool's error output, a timeout, an exit) becomes a readable error naming the file, the reason logged
  # the version is named in the log only
  defp version_failure({:error, reason}, name, version),
    do: version_failure(reason, name, version)

  defp version_failure(%Bonfire.Fail{} = fail, _name, _version), do: fail

  defp version_failure({:missing_executable, tool} = reason, name, version) do
    # the tool's name goes to the log only, the person uploading has no use for it
    warn(
      reason,
      "Could not process #{name}, version #{inspect(version)}, a tool it needs is not installed: #{inspect(tool)}"
    )

    %Bonfire.Fail{
      code: :file_processing_failed,
      message: l("A tool needed to process the file is not installed"),
      status: 422
    }
  end

  defp version_failure(reason, name, version) do
    case reason do
      {:timeout, ms} ->
        warn(
          reason,
          "Could not process #{name}, version #{inspect(version)}, timed out after #{ms} ms"
        )

      _ ->
        warn(reason, "Could not process #{name}, version #{inspect(version)}")
    end

    %Bonfire.Fail{
      code: :file_processing_failed,
      message:
        l(
          "Could not process %{name}. It may be damaged, or not the type of file it claims to be.",
          name: name
        ),
      status: 422
    }
  end

  @doc "The refusal of a file over the maximum size of its definition."
  def file_too_large(max_file_size) do
    %Bonfire.Fail{
      code: :file_too_large,
      message: "This file exceeds the maximum upload size of #{Sizeable.filesize(max_file_size)}",
      status: 413
    }
  end

  @doc "The refusal of a file of a type its definition does not allow."
  def file_type_not_allowed(media_type) do
    %Bonfire.Fail{
      code: :file_type_not_allowed,
      message: "Files with the format of #{media_type} are not allowed",
      status: 415
    }
  end

  defp maybe_move(true, upload_filename, final_filename) do
    new_tmp_filename =
      "#{upload_filename}_#{final_filename}"
      |> debug("new_tmp_filename")

    with :ok <- File.rename(upload_filename, new_tmp_filename) do
      {:ok, new_tmp_filename}
    else
      e ->
        error(e)
        {:ok, upload_filename}
    end
  end

  defp maybe_move(_, upload_filename, _), do: {:ok, upload_filename}

  def file_extension(path) when is_binary(path) do
    (path
     |> URI.parse()
     |> Map.get(:path) || path)
    |> Path.extname()
    |> String.downcase()
  end

  def file_extension_only(path) do
    file_extension(path) |> String.trim_leading(".")
  end

  def has_extension?(url, extensions)
      when is_binary(url) and (is_list(extensions) or is_binary(extensions)) do
    (url
     |> URI.parse()
     |> Map.get(:path) || url || "")
    |> String.ends_with?(extensions)
  end

  def has_extension?(_, _), do: false

  @doc "How many objects `media` is attached to (one indexed count), eg. to say how many posts an alt text change also affects."
  def attachments_count(media) do
    import Ecto.Query, only: [from: 2]
    media_id = Types.uid(media)

    repo().aggregate(from(f in __MODULE__, where: f.media_id == ^media_id), :count)
  end

  @doc """
  Attach a Media to an object.
  """
  def attach_media(_creator, media, object) do
    repo().insert(
      files_changeset(%{id: Types.uid(object), media: media, media_id: Enums.id(media)})
    )
  end

  defp insert({creator, object} = _context, file, file_info, attrs) do
    # first insert media
    media = insert(creator, file, file_info, attrs)

    # then attach media to object
    attach_media(creator, media, object)

    media
  end

  # the file goes on the row it was fetched for, rather than on a new one
  defp insert(creator, file, file_info, %{fill: %Media{} = media} = attrs) do
    Media.update_file(creator, media, file, file_info, Map.delete(attrs, :fill))
  end

  defp insert(creator, file, file_info, attrs) do
    Media.insert(creator, file, file_info, attrs)
  end

  defp context_id({creator, _object}) do
    Types.uid(creator)
  end

  defp context_id(creator) do
    Types.uid(creator)
  end

  @doc """
  The definition (uploader) for a file of the `media_type` in `file_info`, or `{:error, reason}` for a type no definition takes. `module` is used instead of the document definition, and when `file_info` has no `media_type`.

  `image/*`, `video/*` and `audio/*` are what a remote file has when only its kind is known (see `ap_receive_attachments/3`): they give the image, video and document definition, whose checks on the fetched file then decide whether it is taken, and what its type is. Limit: audio has no definition of its own, so a file of kind `audio/*` is stored if it is of any type the document definition takes (eg. a PDF).
  """
  def definition_module(module \\ nil, file_info)

  def definition_module(_fallback, %{media_type: "image/*"}), do: Bonfire.Files.ImageUploader
  def definition_module(_fallback, %{media_type: "video/*"}), do: Bonfire.Files.VideoUploader

  def definition_module(fallback, %{media_type: "audio/*"}),
    do: fallback || Bonfire.Files.DocumentUploader

  def definition_module(fallback, %{media_type: media_type}) when not is_nil(media_type) do
    cond do
      Enum.member?(Bonfire.Files.ImageUploader.allowed_media_types(), media_type) ->
        debug(media_type, "using ImageUploader definition based on file type")
        Bonfire.Files.ImageUploader

      Enum.member?(Bonfire.Files.VideoUploader.allowed_media_types(), media_type) ->
        debug(media_type, "using VideoUploader definition based on file type")
        Bonfire.Files.VideoUploader

      true ->
        if Enum.member?(all_allowed_media_types(), media_type) do
          debug(
            media_type,
            "using DocumentUploader definition based on file type"
          )

          fallback || Bonfire.Files.DocumentUploader
        else
          {:error, Bonfire.Fail.fail(:file_type_not_allowed, media_type)}
        end
    end

    # |> IO.inspect(label: "definition_module")
  end

  def definition_module(module, _file_info) do
    module
  end

  @doc "The types that `definition_module/2` gives the document definition (those that the image and video definitions do not take), from the `:all_allowed_media_types` config."
  def all_allowed_media_types do
    Bonfire.Common.Config.get_ext(
      :bonfire_files,
      # all other
      :all_allowed_media_types,
      # fallback:
      ["application/pdf"]
    )
  end

  # defp insert_files(context, %Media{} = media, object) when is_binary(object) or is_map(object) do
  #   repo().insert_all(Files, conflict_target: :media) do
  # end

  defp files_changeset(pub \\ %Files{}, params) do
    # to attach media to an object
    pub
    |> Changeset.cast(params, @cast)
    |> Changeset.validate_required(@required)
    |> Changeset.assoc_constraint(:media)
    |> Changeset.unique_constraint([:id, :media_id])
  end

  # Return the URL that a local file has.

  defp url_expiration_ttl do
    # takes hours, outputs seconds
    Config.get([:bonfire_files, :url_expiration_ttl], 6) * 60 * 60
  end

  defp url_cache_ttl do
    # takes hours, outputs milliseconds
    Config.get([:bonfire_files, :url_cache_ttl], 6) * 60 * 60 * 1_000
  end

  defp maybe_rewrite_asset_host(url, host_url) when is_binary(url) and is_binary(host_url) do
    String.replace(url, Config.get([:bonfire_files, :default_asset_url], ""), host_url)
  end

  defp maybe_rewrite_asset_host(url, _), do: url

  def remote_url(module \\ nil, media, version \\ :default, opts \\ [])

  def remote_url(module, %{file: %Entrepot.Locator{id: _} = locator}, version, opts) do
    maybe_cached_entrepot_url(locator, version_key(module, locator, version), opts)
  end

  def remote_url(module, %Entrepot.Locator{id: id} = locator, version, opts)
      when is_binary(id) do
    maybe_cached_entrepot_url(locator, version_key(module, locator, version), opts)
  end

  def remote_url(module, %Media{} = media, version, opts)
      when is_atom(module) and not is_nil(module) do
    case media.path do
      "http" <> _ = url ->
        # Handle remote media (federated content)
        # Only return URL for default version - thumbnail versions don't exist for remote content
        if version in [:default, nil], do: url, else: nil

      # TODO: remove with the compat paths, once the Waffle-era files are migrated
      _ ->
        LegacyWaffleHelpers.url(module, media, version, opts)
    end
  end

  def remote_url(module, media_id, version, opts)
      when is_binary(media_id) and is_atom(module) do
    if opts[:preload_if_needed] == false do
      # Do not query for media, return error
      err(media_id, "Media data was not loaded")
      nil
    else
      case Media.one(id: media_id) do
        {:ok, media} ->
          remote_url(module, media, version, opts)

        _ ->
          warn(
            media_id,
            "Media not found"
          )

          nil
      end
    end
  end

  def remote_url(_, %Media{} = media, version, opts) do
    case media_module(media) do
      nil -> remote_url_fallback(media)
      module -> remote_url(module, media, version, opts)
    end
  end

  def remote_url(_, media, _, _opts) do
    remote_url_fallback(media)
  end

  @doc "The key of the version of `module` in the locator: `<definition>:<version>` (eg. `\"icon:default\"`) when the row has had that definition's versions added, else the version as it was asked for (`nil` when none), so a row made by one definition answers as it always did."
  def version_key(module, %Entrepot.Locator{metadata: %{} = metadata}, version)
      when is_atom(module) and not is_nil(module) do
    with name when is_binary(name) <- Bonfire.Files.Definition.short_name(module),
         key = "#{name}:#{version || :default}",
         true <- is_map(metadata[key]) do
      key
    else
      _ -> version
    end
  end

  def version_key(_module, _locator, version), do: version

  def remote_url_fallback(%{path: "http" <> _ = url}) do
    url
  end

  def remote_url_fallback(media) do
    warn(
      media,
      "remote_url called with unexpected arguments"
    )

    nil
  end

  def local_path(module \\ nil, media, version \\ :default)

  def local_path(module, %{file: %Entrepot.Locator{id: id} = locator}, version)
      when is_binary(id),
      do: entrepot_storage_apply(:path, locator, version_key(module, locator, version), [])

  def local_path(module, %Entrepot.Locator{id: id} = locator, version) when is_binary(id),
    do: entrepot_storage_apply(:path, locator, version_key(module, locator, version), [])

  # TODO: remove with the compat paths, once the Waffle-era files are migrated
  def local_path(module, %Media{} = media, version) when is_atom(module) and not is_nil(module),
    do: LegacyWaffleHelpers.local_path(module, media, version)

  def local_path(module, media_id, version)
      when is_binary(media_id) and is_atom(module) do
    case Media.one(id: media_id) do
      {:ok, media} ->
        local_path(module, media, version)

      _ ->
        nil
    end
  end

  def local_path(_, %Media{} = media, version) do
    case media_module(media) do
      nil -> nil
      module -> local_path(module, media, version)
    end
  end

  def local_path(_, _, _), do: nil

  def maybe_update_media_assoc(creator, %{files: files, media: media} = _object, changeset, attrs)
      when is_list(files) or (is_nil(files) and is_list(media)) or is_nil(media) do
    # Preload the current files association - NOTE: should actually be done in the caller of maybe_update_media_assoc before preparing the changeset
    # object = repo().preload(object, :files)

    # Get the raw attachment data from the update
    primary_image = attrs[:primary_image]
    attachments = attrs[:attachments]

    # Process the new attachments to get the expected final state
    updated_media_list =
      if primary_image || attachments do
        ap_receive_attachments(
          creator,
          primary_image,
          attachments
        )
      else
        []
      end

    # Compare current media with what should be there after the update
    current_media_ids = (media || []) |> Enums.ids() |> MapSet.new()
    new_media_ids = updated_media_list |> Enums.ids() |> MapSet.new()

    # Only update if the media has actually changed
    # TODO: an edit that changes only which media is the cover is not written, as only the media ids are compared: compare each media's cover flag too, once an edit can change the cover
    if not MapSet.equal?(current_media_ids, new_media_ids) do
      replace_files_assoc(changeset, updated_media_list)
    end
  end

  @doc """
  Makes `object`'s media the ones at `urls`, eg. when the site a post was imported from changed its featured image: when the URLs differ from those of its media now, `make_media` (a function with no arguments) is called for the new media, which replace all of its files. Media are compared by URL, so the same ones are kept rather than made again, and nothing is called or written when they match. `make_media` may return `:keep` to leave the object's media as they are, eg. when none of the new media could be made: nothing is written then. Returns `{:ok, object}`.
  """
  def update_object_media(%{} = object, urls, make_media) when is_function(make_media, 0) do
    object = repo().preload(object, [files: :media], force: true)

    current = object.files |> Enum.map(& &1.media.path) |> MapSet.new()

    if current == urls |> List.wrap() |> Enums.filter_empty([]) |> MapSet.new() do
      {:ok, object}
    else
      case make_media.() do
        :keep ->
          {:ok, object}

        media ->
          object
          |> Ecto.Changeset.change()
          |> Bonfire.Files.Acts.AttachMedia.cast(media |> List.wrap() |> List.flatten())
          |> repo().update()
      end
    end
  end

  defp replace_files_assoc(changeset, updated_media_list) do
    # Convert media objects to the format expected by put_assoc
    files_data =
      List.wrap(updated_media_list)
      |> Enum.uniq_by(&Enums.id/1)
      |> Enum.map(fn
        {:error, e} ->
          raise Bonfire.Fail, invalid_argument: e

        media ->
          %{media_id: Enums.id(media), media: media, primary_image: e(media, :primary_image, nil)}
      end)

    # Use put_assoc to replace all files (this handles additions, deletions, and replacements)
    # Now works because we changed :on_replace to :delete in the schema
    changeset
    |> Ecto.Changeset.put_assoc(:files, files_data)
    |> repo().update()
  end

  @doc "Deletes the files of a media (or media id). Only the media's creator or an instance admin (as `current_user` in opts) can, unless `skip_boundary_check: true`; anything that isn't a media or its id needs `skip_boundary_check: true`."
  def delete_files(module \\ nil, media, opts \\ []) do
    opts = Bonfire.Common.Opts.to_options(opts)

    cond do
      opts[:skip_boundary_check] == true ->
        do_delete_files(module, media, opts)

      is_binary(media) ->
        with {:ok, media} <- Media.one(id: media) do
          delete_files(module, media, opts)
        end

      match?(%Media{}, media) and
          Media.may_modify?(Bonfire.Common.Utils.current_user(opts), media) ->
        do_delete_files(module, media, opts)

      true ->
        {:error, :unauthorized}
    end
  end

  defp do_delete_files(module, %{file: %Entrepot.Locator{id: id} = locator} = media, opts)
       when is_binary(id) do
    # a file another live Media holds too (an upload of the same bytes reuses it) stays, with its versions
    if match?(%Media{}, media) and Media.stored_file_shared?(media) do
      :ok
    else
      opts = Bonfire.Common.Opts.to_options(opts)
      result = entrepot_storage_apply(:delete, locator, opts)

      # other metadata (eg. width, blurhash) is not a file, so only the versions are deleted
      # without a module, the media's own metadata names it
      module = module || media_module(media)

      for {version, _id} <- stored_versions(locator, module),
          # a version that was never stored is not an error
          do: entrepot_storage_apply(:delete, locator, version, opts)

      result
    end
  end

  # a bare locator has no module, so its own file goes, and the versions it lists as maps (`max`, a definition's versions), but not the ones only a definition names
  defp do_delete_files(_module, %Entrepot.Locator{id: id} = locator, opts) when is_binary(id) do
    opts = Bonfire.Common.Opts.to_options(opts)
    result = entrepot_storage_apply(:delete, locator, opts)

    for {version, _id} <- stored_versions(locator, nil),
        do: entrepot_storage_apply(:delete, locator, version, opts)

    result
  end

  # TODO: remove with the compat paths, once the Waffle-era files are migrated
  defp do_delete_files(module, %Media{} = media, opts)
       when is_atom(module) and not is_nil(module),
       do: LegacyWaffleHelpers.delete_files(module, media, opts)

  # for old Waffle files, replaced by the above
  # defp do_delete_files(module, %Media{} = media, _opts)
  #      when is_atom(module) and not is_nil(module),
  #  to support old Waffle files
  #      do: module.delete({media.path, media.creator_id})

  defp do_delete_files(module, media_id, opts)
       when is_binary(media_id) and is_atom(module) do
    case Media.one(id: media_id) do
      {:ok, media} ->
        do_delete_files(module, media, opts)

      _ ->
        nil
    end
  end

  defp do_delete_files(_, %Media{} = media, opts) do
    case media_module(media) do
      nil -> nil
      module -> do_delete_files(module, media, opts)
    end
  end

  defp do_delete_files(_, _, _), do: nil

  defp delete_version_keys(module) when is_atom(module) and not is_nil(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :versions, 0),
      do: module.versions() -- [:default],
      else: []
  end

  defp delete_version_keys(_), do: []

  @doc false
  # the versions stored besides the default file, as `{key, file id}`, each file once: the ones the definition names (a bare id, or a map), and any other key that holds a version map (`max`, a definition's `<definition>:<version>`). A version that is the default file itself (`max` of a small upload) is not listed
  def stored_versions(%Entrepot.Locator{id: id, metadata: %{} = metadata}, module) do
    named =
      for version <- delete_version_keys(module),
          do: {version, version_file_id(metadata, version)}

    mapped =
      for {key, %{} = value} <- metadata,
          not Enum.any?(named, fn {version, _} -> to_string(version) == to_string(key) end),
          do: {key, version_file_id(value)}

    (named ++ mapped)
    |> Enum.filter(fn {_key, version_id} -> is_binary(version_id) and version_id != id end)
    |> Enum.uniq_by(fn {_key, version_id} -> version_id end)
  end

  def stored_versions(_locator, _module), do: []

  defp version_file_id(metadata, version),
    do: version_file_id(metadata[version] || metadata[to_string(version)])

  defp version_file_id(version_id) when is_binary(version_id), do: version_id
  defp version_file_id(%{"id" => version_id}), do: version_id
  defp version_file_id(%{id: version_id}), do: version_id
  defp version_file_id(_), do: nil

  # a Media straight after insert holds `:module`, one loaded from the DB holds "module"
  @doc false
  def media_module(%{metadata: %{} = metadata}) do
    case Types.maybe_to_atom(metadata["module"] || metadata[:module]) do
      module when is_atom(module) and not is_nil(module) -> module
      _ -> nil
    end
  end

  def media_module(_), do: nil

  def redirect_entrepot_url(path, storage \\ nil) do
    "/files/redir/#{entrepot_storage_name(storage)}/#{path}"
  end

  @doc """
  The URL a `/files/redir/<storage>/<path>` request redirects to, or nil. Besides `local` and `s3`, `storage` can be a key in `config :bonfire_files, redir_storages: %{"key" => kind}`, where `kind` is:

  - `:lookup`: `path` is the usual upload path (`[data/uploads/]<creator>/<dir>/<media id>.<ext>`), and the `Media` with that id is found and redirected to wherever its file is (eg. still on a site it was imported from). Cached like the other URLs.
  - `{:alias, "local"}` (or `"s3"`): the same as that storage, no lookup (eg. once those files are stored here, at those paths).

  A path with a `..` segment gives nil.

  The `:lookup` answer for a link to a remote file that a media provider was asked to store is, besides a URL, `{:temporary, url}` (the URL is only for now: the provider has not got the media yet and the kind's `fallback_<kind>` knob says `:origin`, or the provider's URL can't be built) or `:preparing` (the knob says `:local_cache`, so there is no URL to give yet). The controller answers those with a short cache, and `:preparing` with a placeholder image.
  """
  def redir_url(path, storage) when is_binary(path) do
    cond do
      ".." in String.split(path, "/") ->
        nil

      # our own storages need no config read
      is_map_key(@entrepot_storage_map, storage) ->
        cached_entrepot_storage_url(path, storage)

      true ->
        case redir_storage_kind(storage) do
          {:alias, other} -> cached_entrepot_storage_url(path, other)
          :lookup -> cached_lookup_redir_url(path)
          _ -> cached_entrepot_storage_url(path, storage)
        end
    end
  end

  @doc """
  The configured `/files/redir` storage keys (see `redir_url/2`), as a map of each key (a string) to what it stands for. Put as a map, they come back from the database after a restart as a keyword list with atom keys, so they're always read through this.
  """
  def redir_storages do
    case Config.get([:bonfire_files, :redir_storages], %{}) do
      storages when is_map(storages) or is_list(storages) ->
        Map.new(storages, fn {key, kind} -> {to_string(key), kind} end)

      _ ->
        %{}
    end
  end

  @doc """
  The storage names a `/files/redir/<name>/<id>` URL can have: our own (`"local"`, `"s3"`) and each key of `redir_storages/0`. For finding a file by its id whichever of them a stored URL names (see `Bonfire.Files.InlineMedia`).

  Limits: only the names known now. A URL naming a key since removed from config isn't listed, nor is `remote` (a lookup that exists with no config, see `Bonfire.Files.RemoteMedia.pending_link_url/1`). Alternative: `redir_storages/0` for the configured keys alone.
  """
  def redir_storage_names,
    do: Enum.uniq(@entrepot_storage_keys ++ Map.keys(redir_storages()))

  # what a configured `/files/redir` storage key stands for (see `redir_url/2`), or nil
  # `remote`, a lookup by the media's id, is there without config: it is the storage that pages link a pending remote file to (see `Bonfire.Files.RemoteMedia.pending_link_url/1`); a configured `remote` key replaces it
  defp redir_storage_kind(name) when is_binary(name),
    do: redir_storages()[name] || if(name == "remote", do: :lookup)

  defp redir_storage_kind(_), do: nil

  # the answer is cached for a time that depends on the answer (a hold still `:enqueued` is asked again soon), which `Cache.maybe_apply_cached/3` can't do: it takes `expire:` before the call. The answer is wrapped, so a cached `nil` (no such media) is told from a miss
  defp cached_lookup_redir_url(path) do
    media_id = path |> Path.basename() |> Path.rootname()
    key = "redir_lookup:#{media_id}"

    case Bonfire.Common.Cache.get(key) do
      {:ok, {:redir, answer}} ->
        answer

      _ ->
        answer = lookup_redir_url(media_id)
        Bonfire.Common.Cache.put(key, {:redir, answer}, expire: redir_answer_ttl(answer))
        answer
    end
  end

  defp redir_answer_ttl({:temporary, _url}), do: url_cache_ttl_enqueued()
  defp redir_answer_ttl(:preparing), do: url_cache_ttl_enqueued()
  defp redir_answer_ttl(_), do: url_cache_ttl()

  @doc "How long, in milliseconds, a `/files/redir` answer that is only for now is kept (the config `[:bonfire_files, :url_cache_ttl_enqueued]`, 1 minute by default): the answer for a media whose provider has not got it yet, and the origin when the provider's URL can't be built. It is also the `max-age` a client may keep it (in seconds)."
  def url_cache_ttl_enqueued,
    do: Config.get([:bonfire_files, :url_cache_ttl_enqueued], to_timeout(minute: 1))

  @doc "The seconds a client is told to wait before asking again for a media a provider is still preparing (the config `[:bonfire_files, :placeholder_retry_after]`, 30 by default)."
  def placeholder_retry_after,
    do: Config.get([:bonfire_files, :placeholder_retry_after], 30)

  # a row that a provider was asked to store: asks the provider (once per cache time) while the hold is `:enqueued`. Never the origin while the provider may still get it, unless the kind's `fallback_<kind>` knob says `:origin`
  defp hotlink_redir_answer(%Media{id: media_id} = media, origin_url) do
    case Bonfire.Files.Fasp.hold_for(media_id) do
      %Bonfire.Files.Hold{} = hold ->
        {:ok, hold} = Bonfire.Files.Fasp.check_hold(hold)

        case hold.status do
          :ok -> provider_redir_answer(media_id, origin_url)
          :rejected -> origin_url
          :enqueued -> enqueued_redir_answer(media, origin_url)
        end

      _ ->
        origin_url
    end
  end

  defp provider_redir_answer(media_id, origin_url) do
    with {:ok, %Media{file: %Entrepot.Locator{}} = media} <- Media.one(id: media_id),
         url when is_binary(url) <- remote_url(nil, media) do
      url
    else
      # the provider's URL can't be built now (eg. its namespace): the origin, for a short time
      _ -> {:temporary, origin_url}
    end
  end

  defp enqueued_redir_answer(media, origin_url) do
    case Bonfire.Files.RemoteMediaPresets.fallback(media) do
      :local_cache -> :preparing
      _ -> {:temporary, origin_url}
    end
  end

  defp lookup_redir_url(media_id) do
    case Needle.UID.valid?(media_id) && Media.one(id: media_id) do
      # held by a media provider: its file's URL is the provider's, whatever the origin `path` is
      {:ok, %Media{file: %Entrepot.Locator{storage: storage}} = media}
      when storage in [Bonfire.Files.FaspStorage, "Elixir.Bonfire.Files.FaspStorage"] ->
        remote_url(nil, media)

      # a link to its origin with a provider hold: the hold decides
      {:ok, %Media{file: nil, path: "http" <> _ = url} = media} ->
        hotlink_redir_answer(media, url)

      {:ok, %Media{path: "http" <> _ = url}} ->
        url

      # its file is stored here now (see `store_at/3`), at its locator's path in this instance's storage: its locator still names the lookup, which would lead back here. Not through `cached_entrepot_url/3`, whose cache is by path, so it may hold the lookup's own URL for this path (this lookup's answer is cached already)
      {:ok, %Media{file: %Entrepot.Locator{id: id}, path: id}} ->
        do_entrepot_url(%Entrepot.Locator{id: id, storage: entrepot_storage(nil)}, nil)

      {:ok, %Media{} = media} ->
        remote_url(nil, media)

      _ ->
        nil
    end
  end

  def cached_entrepot_storage_url(path, storage \\ nil) do
    storage =
      entrepot_storage(storage)
      |> debug("storage for #{storage}")

    cached_entrepot_url(%Entrepot.Locator{id: path, storage: storage})
  end

  def maybe_cached_entrepot_url(%Entrepot.Locator{id: _} = locator, version \\ nil, opts \\ []) do
    if opts[:permanent] || opts[:cache] == false do
      # no need to cache the redir URL
      do_entrepot_url(locator, version, opts)
    else
      cached_entrepot_url(locator, version, opts)
    end
  end

  @doc """
  The URL of `locator` (for `version`), kept in the cache by the locator's path and version, for as long as `[:bonfire_files, :url_cache_ttl]` says.

  A locator in a `:lookup` `/files/redir` storage (see `redir_url/2`) is not cached, neither read from nor written to the cache: its URL is our own `/files/redir/<storage>/<path>` path, which costs nothing to build, and the cache is by path alone, so a stored copy would still be handed back for that path once the storage is an alias (the redirect would lead to itself).

  Limits: whether a storage is a lookup is read from the config at each call. Alternative: `maybe_cached_entrepot_url/3` skips the cache for a permanent URL or with `cache: false`, and goes through this otherwise.
  """
  def cached_entrepot_url(
        %Entrepot.Locator{id: id, storage: storage} = locator,
        version \\ nil,
        opts \\ []
      ) do
    if redir_storage_kind(storage) == :lookup do
      do_entrepot_url(locator, version, opts)
    else
      cache_key = "e_url:#{id}:#{version}"
      # debug(cache_key, "cache_key")

      Bonfire.Common.Cache.maybe_apply_cached(
        &do_entrepot_url/3,
        [locator, version, opts],
        cache_key: cache_key,
        expire: url_cache_ttl()
      )
    end
  end

  defp do_entrepot_url(locator, version, opts \\ []) do
    entrepot_storage_apply(
      :url,
      locator,
      version,
      opts |> Keyword.put_new(:expires_in, url_expiration_ttl())
    )
    # |> debug("entrepot_url")
    ~> maybe_rewrite_asset_host(Config.get([:bonfire_files, :asset_url]))

    # |> debug("rew_url")
  end

  @doc "The name of this instance's own storage, `\"local\"` or `\"s3\"`, as uploads use it (see `Bonfire.Files.CapsuleIntegration.Attacher.storages/2`). A storage name we don't know (eg. in an older URL) is this one."
  def default_storage_name do
    if Config.get([:bonfire_files, :storage], :local) == :s3, do: "s3", else: "local"
  end

  defp entrepot_storage(str) when is_binary(str),
    do: Map.get(@entrepot_storage_map, str) || @entrepot_storage_map[default_storage_name()]

  defp entrepot_storage(module) when is_atom(module) and not is_nil(module), do: module
  defp entrepot_storage(_), do: @entrepot_storage_map[default_storage_name()]

  defp entrepot_storage_name(module) when is_atom(module) do
    Enum.find_value(@entrepot_storage_map, fn {k, v} -> if v == module, do: k end) ||
      default_storage_name()
  end

  # a configured `/files/redir` storage key names itself
  defp entrepot_storage_name(name) when is_binary(name) do
    if redir_storage_kind(name), do: name, else: default_storage_name()
  end

  defp entrepot_storage_name(_), do: default_storage_name()

  # public only so `LegacyWaffleHelpers.delete_files/3` can call it
  @doc false
  def entrepot_storage_apply(fun, locator, version \\ nil, opts)

  def entrepot_storage_apply(fun, %{storage: storage} = locator, version, opts)
      when is_binary(storage) do
    case storage
         # backward compatibility
         |> String.replace("Capsule", "Entrepot")
         |> Types.maybe_to_module() do
      nil ->
        case redir_storage_kind(storage) do
          nil -> error(storage, "Storage module not found")
          kind -> redir_storage_apply(kind, fun, locator, version, opts)
        end

      storage ->
        entrepot_storage_apply(fun, Map.put(locator, :storage, storage), version, opts)
    end
  end

  def entrepot_storage_apply(fun, %Entrepot.Locator{id: id, storage: storage}, version, opts)
      when (is_nil(version) or version == :default) and
             is_atom(storage) and not is_nil(storage) do
    info(storage, "storage module")

    maybe_apply_or_redirect_entrepot(storage, fun, id, opts)
  end

  def entrepot_storage_apply(
        fun,
        %Entrepot.Locator{id: _id, storage: storage, metadata: %{} = metadata},
        version,
        opts
      )
      when is_atom(storage) and not is_nil(storage) do
    info(storage, "storage module")

    case metadata
         |> debug("metadata")
         |> Map.get(version) ||
           metadata
           |> Map.get(to_string(version)) do
      version_id when is_binary(version_id) ->
        maybe_apply_or_redirect_entrepot(storage, fun, version_id, opts)

      # a version stored with its details (see `Bonfire.Files.Definition.store_extra_versions/4`)
      %{"id" => version_id} when is_binary(version_id) ->
        maybe_apply_or_redirect_entrepot(storage, fun, version_id, opts)

      %{id: version_id} when is_binary(version_id) ->
        maybe_apply_or_redirect_entrepot(storage, fun, version_id, opts)

      e ->
        debug(e, "version '#{inspect(version)}' not found")
        nil
    end
  end

  # the provider's URL never expires and needs no refresh through us, so it is the permanent URL too (`/files/redir/<storage>/<id>` has no media to find from the id alone)
  def maybe_apply_or_redirect_entrepot(Bonfire.Files.FaspStorage = storage, :url, id, opts),
    do: Utils.maybe_apply(storage, :url, [id, opts])

  def maybe_apply_or_redirect_entrepot(storage, :url, version_or_id, opts) do
    if opts[:permanent] do
      # if we are federating or otherwise publishing or storing a URL, we use a Bonfire URL that can generate and redirect to freshly signed S3 URLs
      redirect_entrepot_url(version_or_id, storage)
    else
      Utils.maybe_apply(storage, :url, [version_or_id, opts])
    end
  end

  def maybe_apply_or_redirect_entrepot(storage, fun, version_or_id, opts) do
    Utils.maybe_apply(storage, fun, [version_or_id, opts])
  end

  # a file in a configured `/files/redir` storage (see `redir_url/2`): an alias is the storage it stands for; a lookup's file is elsewhere (eg. still on the site it was imported from), so its URL is the `/files/redir` one, and there's no file here to read or delete
  defp redir_storage_apply({:alias, other}, fun, locator, version, opts),
    do:
      entrepot_storage_apply(
        fun,
        Map.put(locator, :storage, entrepot_storage(other)),
        version,
        opts
      )

  defp redir_storage_apply(:lookup, :url, %{id: id, storage: name}, version, _opts)
       when version in [nil, :default],
       do: redirect_entrepot_url(id, name)

  defp redir_storage_apply(:lookup, :delete, _locator, _version, _opts), do: :ok
  defp redir_storage_apply(_kind, _fun, _locator, _version, _opts), do: nil

  defp init_file(file) do
    file
    |> Bonfire.Common.Enums.input_to_atoms()
    |> Entrepot.LocalFile.new()
  end

  def extract_metadata(path) when is_binary(path) do
    with {:ok, info} <- maybe_get_metadata(path),
         {:ok, stat} <- File.stat(path) do
      metadata =
        info
        |> Map.replace_lazy(:media_type, &Bonfire.Files.MimeTypes.normalize_type/1)
        |> Bonfire.Files.MimeTypes.put_heif_type(path)
        |> Map.put(:size, stat.size)

      {:ok, metadata}
    end
  end

  def extract_metadata(%{path: path}), do: extract_metadata(path)

  defp maybe_get_metadata(path) do
    if(Code.ensure_loaded?(TwinkleStar)) do
      TwinkleStar.from_filepath(path)
    else
      %{}
    end
  end

  def data_url(content, mime_type) do
    image_base64 = Base.encode64(content)
    ["data:", mime_type, ";base64,", image_base64]
  end

  def full_url(module, media, version \\ nil, opts \\ []) do
    case remote_url(module, media, version, opts) do
      "/" <> _ = path -> Bonfire.Common.URIs.base_url() <> path
      url -> url
    end
  end

  def permanent_url(module, media, version \\ nil, opts \\ []) do
    full_url(module, media, version, Keyword.put(opts, :permanent, true))
  end

  @doc """
  The URL of the origin a received `media` came from, when a media provider holds its file (its file is in `Bonfire.Files.FaspStorage`), else `nil`.

  What we show of such a row is the provider's URL (`remote_url/4`), but what we federate or place in a body keeps the origin's, so the provider's URL is not handed to other servers. Used by `ap_publish_activity/1`, `stored_versions_list/1`, `ap_publish_link/1` and `inline_url/1`.

  Limits: it looks at the row only (no query), so it needs `file` loaded; a row with no `http` path has no origin and gives `nil`. Alternative: `permanent_url/4` for the URL of a file that is ours.
  """
  def origin_url_if_held(%{
        path: "http" <> _ = url,
        file: %Entrepot.Locator{storage: storage}
      })
      when storage in [Bonfire.Files.FaspStorage, "Elixir.Bonfire.Files.FaspStorage"],
      do: url

  def origin_url_if_held(_), do: nil

  @doc "The URL that places `media` in a body (see `Bonfire.Files.InlineMedia`): for an upload, its `permanent_url/4`, the same URL its `attachment` federates with; for remote media or a link, its own URL."
  def inline_url(%{media: %Media{} = media}), do: inline_url(media)

  # a file in a storage of ours (or a configured one, see `redir_url/2`, eg. an imported site's still on that site): its `/files/redir` URL, even while its `path` is elsewhere
  def inline_url(%Media{file: %Entrepot.Locator{}} = media),
    do: origin_url_if_held(media) || permanent_url(nil, media)

  def inline_url(%Media{path: "http" <> _ = url}), do: url
  def inline_url(%Media{} = media), do: permanent_url(nil, media)
  def inline_url(_), do: nil

  @doc "Records that `media`'s file is in `storage` (a configured `/files/redir` storage, see `redir_url/2`) at the path an upload of its type gets (`data/uploads/<creator>/<dir>/<media id>.<ext>`), so its URL is that storage's, while its `path` stays where the file is now. Returns the updated `Media`, or it as it is when it already has a file, or an error when this instance doesn't take uploads of its type (so it can never be stored here)."
  def put_storage_locator(%Media{file: %Entrepot.Locator{}} = media, _storage), do: {:ok, media}

  def put_storage_locator(%Media{} = media, storage) when is_binary(storage) do
    case definition_module(nil, %{media_type: media.media_type}) do
      {:error, _} = error ->
        error

      module ->
        media
        |> Ecto.Changeset.cast(
          %{
            file: %{
              storage: storage,
              id:
                "data/uploads/#{media.creator_id}/#{module.prefix_dir()}/#{media.id}#{file_extension(media.path)}"
            }
          },
          [:file]
        )
        |> repo().update()
    end
  end

  @doc """
  Stores the file at `source_path` (a local file) for `media`, whose locator names where its file goes (see `put_storage_locator/2`) while its `path` is still elsewhere (eg. on a site it was imported from): transformed as an upload of its type is (eg. an image resized within `Bonfire.Files.ImageUploader`'s bounds), and put in this instance's storage (disk or S3) at that locator's path. Its id and locator stay, so its attachments, the bodies that place it and what was federated with it keep working; its `path` becomes the locator's path, as a stored file's is, and its metadata gets the stored file's (eg. dimensions and blurhash). The other site's URLs stay in its metadata `urls`, so `Bonfire.Files.Media.many_by_urls/1` still finds it.

  A `Media` already stored is returned as it is, so this can run again over the same ones.
  """
  def store_at(media, source_path, opts \\ [])

  def store_at(%Media{file: %Entrepot.Locator{id: id}, path: id} = media, _source_path, _opts),
    do: {:ok, media}

  def store_at(%Media{file: %Entrepot.Locator{id: id}} = media, source_path, _opts)
      when is_binary(id) and is_binary(source_path) do
    name = Path.basename(id)

    with {:ok, file_info} <- extract_metadata(source_path),
         module when is_atom(module) and not is_nil(module) <-
           definition_module(nil, %{media_type: media.media_type}),
         {:ok, versions} <-
           module.prepare({
             %Plug.Upload{
               filename: name,
               path: source_path,
               content_type: file_info[:media_type]
             },
             %{creator_id: media.creator_id, file_info: file_info, skip_size_limit: true}
           }),
         {:ok, %{size: size}} <- File.stat(Entrepot.Upload.path(versions)),
         storage = Bonfire.Files.CapsuleIntegration.Attacher.storages(versions, module)[:store],
         # at the locator's own path, rather than the definition's usual prefix and a new name; a file already there (eg. from a run stopped before its `Media` was updated) is left
         {:ok, _} <-
           storage.put(versions,
             prefix: Path.dirname(id),
             name: name,
             content_type: file_info[:media_type],
             skip_existing: true
           ) do
      stored_metadata =
        module.build_metadata(versions, :store, [])
        |> Map.new(fn {key, value} -> {to_string(key), value} end)

      media
      |> Ecto.Changeset.change(
        path: id,
        size: size,
        metadata:
          (media.metadata || %{})
          |> Map.merge(stored_metadata)
          |> Map.put("module", to_string(module))
      )
      |> repo().update()
    else
      {:error, _} = e -> e
      other -> error(other, "Could not store the file")
    end
  end

  def store_at(media, _source_path, _opts),
    do: error(media, "Only a media with a storage locator can be stored at it")

  @doc """
  Moves a media's files (the default one and each of its versions) to another storage: copies them with `Entrepot.copy/3`, checks the copies, then points the media's locator at `dest_storage`. Its id, `path` and the ids of its versions stay, so everything that links it keeps working. Reads pick the storage from the locator, so media on two storages can be read at once.

  A media already on `dest_storage` is returned as it is, so this can run again over the same ones. A media with no file (a remote or link one) gives `{:error, :no_file}`.

  Options:
  - `delete_source: true`: after the row is updated, delete the source files (never before, and never when a copy failed).
  - `copy_opts:` options for `Entrepot.copy/3`, eg. `source: [...]` for a source S3 with other credentials than the destination's.

  With `delete_source: true`, a `/files/redir` URL that names the old storage points at the deleted file. That includes the URL in post bodies here and in copies of them already federated (the redirect builds a `local` or `s3` URL with no lookup of the media). Where a body places the media (see `Bonfire.Files.InlineMedia`) it still finds it, but a copy elsewhere or a link to the old URL breaks. Alternative: keep the source (the default), and delete it later once no such URL is wanted.

  Check of the copies: each must exist in the destination, and where the source and the destination both have a local path their sizes must be equal. A copy that fails the check is removed from the destination and the media is left as it was. For a destination without a local path (S3) only the existence is checked.

  For an instance: switch `config :bonfire_files, :storage` first, so no new file lands on the old storage, then move, then delete the sources in a second pass. Moving first leaves a window of uploads on the old storage, which a second move run also finds.
  """
  def move_to_storage(media, dest_storage, opts \\ [])

  def move_to_storage(
        %Media{file: %Entrepot.Locator{id: id} = locator} = media,
        dest_storage,
        opts
      )
      when is_binary(id) and is_atom(dest_storage) do
    with {:ok, source_storage} <- locator_storage(locator) do
      if source_storage == dest_storage do
        {:ok, media}
      else
        do_move_to_storage(media, locator, source_storage, dest_storage, opts)
      end
    end
  end

  def move_to_storage(%Media{}, _dest_storage, _opts), do: {:error, :no_file}

  defp locator_storage(locator) do
    {:ok, Entrepot.storage!(locator)}
  rescue
    # eg. the name of a `/files/redir` storage: its files are not ours to move
    _ -> {:error, :unknown_storage}
  end

  defp do_move_to_storage(media, locator, source_storage, dest_storage, opts) do
    ids = stored_file_ids(media, locator)

    with {:ok, copied_ids} <- copy_files(ids, locator, dest_storage, opts),
         :ok <- verify_copies(copied_ids, source_storage, dest_storage),
         {:ok, moved} <-
           media
           |> Ecto.Changeset.change(file: %{locator | storage: dest_storage})
           |> repo().update() do
      forget_cached_urls(media, locator)

      if opts[:delete_source], do: delete_moved_source(media, locator)

      {:ok, moved}
    else
      {:verify_failed, copied_ids, reason} ->
        # a copy that failed the check must not stay: a run again would take it for a stored file
        for id <- copied_ids, do: dest_storage.delete(id, [])
        error(reason, "Could not move the files of #{media.id}")

      other ->
        other
    end
  end

  # the default file, then the versions named in the locator's metadata (found under the atom or the string key, as `entrepot_storage_apply/4` does)
  defp stored_file_ids(media, %Entrepot.Locator{id: id} = locator),
    do: [
      id
      | for({_key, version_id} <- stored_versions(locator, media_module(media)), do: version_id)
    ]

  defp copy_files(ids, locator, dest_storage, opts) do
    copy_opts = Keyword.put(opts[:copy_opts] || [], :skip_existing, true)

    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, done} ->
      case Entrepot.copy(%{locator | id: id, metadata: %{}}, dest_storage, copy_opts) do
        {:ok, _copied} -> {:cont, {:ok, [id | done]}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  defp verify_copies(ids, source_storage, dest_storage) do
    Enum.find_value(ids, :ok, fn id ->
      case copy_problem(id, source_storage, dest_storage) do
        nil -> nil
        reason -> {:verify_failed, ids, reason}
      end
    end)
  end

  defp copy_problem(id, source_storage, dest_storage) do
    with true <- dest_storage.exists?(id, []) || :missing,
         source when is_binary(source) <- source_storage.path(id, []),
         dest when is_binary(dest) <- dest_storage.path(id, []),
         {:ok, %{size: source_size}} <- File.stat(source),
         {:ok, %{size: dest_size}} <- File.stat(dest),
         true <- source_size == dest_size || {:size, source_size, dest_size} do
      nil
    else
      :missing -> {:not_in_destination, id}
      {:size, _, _} = size -> {:different_size, id, size}
      # a storage with no local path (eg. S3) can only be asked if the file exists
      _ -> nil
    end
  end

  defp forget_cached_urls(media, %Entrepot.Locator{id: id} = locator) do
    for version <- [
          nil,
          :default | for({key, _id} <- stored_versions(locator, media_module(media)), do: key)
        ],
        do: Bonfire.Common.Cache.remove("e_url:#{id}:#{version}")
  end

  # the update has the new locator, so the source files are found through the old one
  # a file that another live media still points at is left (several media can share one stored file)
  defp delete_moved_source(media, old_locator) do
    if source_shared?(media, old_locator),
      do: :ok,
      else: do_delete_files(media_module(media), %{media | file: old_locator}, [])
  end

  # whether another live media still has this `file` (same storage and id), other than the one just moved
  defp source_shared?(media, %Entrepot.Locator{} = old_locator),
    do: Media.stored_file_shared?(%{media | file: old_locator})

  @doc """
  Moves every media whose file is not on `dest_storage` yet (see `move_to_storage/3`), by id, a batch at a time. It can be stopped and run again: a media already moved is no longer selected, and one that failed is tried again by the next run.

  Gives `{:ok, %{moved: count, failed: [{media_id, reason}]}}`. A failure is logged and does not stop the run.

  With `delete_source: true`, a `/files/redir` URL that names the old storage points at the deleted file, in bodies here and in copies already federated (see `move_to_storage/3`). Alternative: keep the source.

  Options (all of `move_to_storage/3`'s, and):
  - `batch_size:` media per batch, 100 by default.
  - `throttle_ms:` pause between batches, 200 by default (as the data migrations).
  - `limit:` the most media to go through, to try on a few first.
  - `creator_id:` only this creator's media.

  From iex, eg. `Bonfire.Files.move_all_to_storage(Entrepot.Storages.S3, limit: 5)`.
  """
  def move_all_to_storage(dest_storage, opts \\ []) when is_atom(dest_storage) do
    do_move_all(dest_storage, opts, nil, opts[:limit], %{moved: 0, failed: []})
  end

  defp do_move_all(_dest_storage, _opts, _after_id, limit, acc) when limit == 0,
    do: {:ok, %{acc | failed: Enum.reverse(acc.failed)}}

  defp do_move_all(dest_storage, opts, after_id, limit, acc) do
    batch_size = Keyword.get(opts, :batch_size, 100)

    batch =
      media_not_on_storage(dest_storage, opts, after_id, min(batch_size, limit || batch_size))

    acc =
      Enum.reduce(batch, acc, fn media, acc ->
        case move_to_storage(media, dest_storage, opts) do
          {:ok, _} ->
            %{acc | moved: acc.moved + 1}

          {:error, reason} ->
            error(reason, "Could not move media #{media.id} to #{inspect(dest_storage)}")
            %{acc | failed: [{media.id, reason} | acc.failed]}
        end
      end)

    if length(batch) < batch_size or (limit && limit <= length(batch)) do
      {:ok, %{acc | failed: Enum.reverse(acc.failed)}}
    else
      Process.sleep(Keyword.get(opts, :throttle_ms, 200))

      do_move_all(
        dest_storage,
        opts,
        List.last(batch).id,
        limit && limit - length(batch),
        acc
      )
    end
  end

  # one query per batch: the next media by id after the last one of the previous batch, with a locator that is not in `dest_storage`
  defp media_not_on_storage(dest_storage, opts, after_id, count) do
    import Ecto.Query, only: [from: 2]
    dest = Atom.to_string(dest_storage)

    from(m in Media,
      where: not is_nil(m.file) and fragment("?->>'storage' IS DISTINCT FROM ?", m.file, ^dest),
      order_by: m.id,
      limit: ^count
    )
    |> then(fn query ->
      if after_id, do: from(m in query, where: m.id > ^after_id), else: query
    end)
    |> then(fn query ->
      if creator_id = opts[:creator_id],
        do: from(m in query, where: m.creator_id == ^creator_id),
        else: query
    end)
    |> repo().all()
  end

  # TODO: a `PrimaryMedia` mixin pointing at an object's main image (as `Bonfire.Geolocate.PrimaryGeolocation` does for its place), instead of a flag in each file's metadata and this split at render time
  def split_primary_image(files) when is_list(files) do
    case files
         |> Enum.sort_by(&Enums.id/1, :desc)
         |> Enum.split_with(&is_primary_image?/1) do
      {[primary | more_primaries], others} -> {primary, more_primaries ++ others}
      {[], others} -> {nil, others}
    end
  end

  def split_primary_image(file) when is_map(file) do
    # Handle single file case
    if is_primary_image?(file) do
      {file, []}
    else
      {nil, [file]}
    end
  end

  def split_primary_image(_), do: {nil, []}

  @doc "Like `split_primary_image/1`, but when none is flagged as the primary image (as the banner of a remote event, sent as an attachment), the first image is the one."
  def split_cover_image(files) do
    case split_primary_image(files) do
      {nil, others} ->
        case Enum.find(List.wrap(files), &image_file?/1) do
          nil -> {nil, others}
          cover -> {cover, Enum.reject(others, &(&1 == cover))}
        end

      split ->
        split
    end
  end

  defp image_file?(file), do: match?("image" <> _, get_media_type(file))

  # the flag is on the link row of the object to the media, or on the media when it was uploaded or read with `media_preloader/0`
  defp is_primary_image?(%{primary_image: true}), do: true
  defp is_primary_image?(%{media: %{primary_image: true}}), do: true
  defp is_primary_image?(_), do: false

  @doc """
  A 1-arity preload function for the `:media` association of an object (a `many_to_many` through the `bonfire_files` link rows), which loads the media with their virtual `primary_image` set from the link row of that object, in one query: `repo().preload(object, media: Bonfire.Files.media_preloader())`, or the same in a query's `preload`.

  Limits: a plain `:media` preload leaves `primary_image` nil on every media, so `split_primary_image/1` finds no cover. A custom preload query cannot reach the link row (Ecto adds the join after it), hence the function. It does not skip soft-deleted media, as the plain preload does not either. For objects loaded with `files: :media`, the flag is already on each link row.
  """
  def media_preloader do
    import Ecto.Query, only: [from: 2]

    fn owner_ids ->
      from(f in Files,
        join: m in assoc(f, :media),
        where: f.id in ^owner_ids,
        select: {f.id, m, f.primary_image}
      )
      |> repo().all()
      |> Enum.map(fn {owner_id, media, primary_image} ->
        {owner_id, %{media | primary_image: primary_image}}
      end)
    end
  end

  def split_media_by_type(files) when is_list(files) do
    files
    |> Enum.sort_by(&Enums.id/1, :desc)
    |> Enum.reduce(%{primary_image: nil, images: [], links: []}, fn file, acc ->
      cond do
        is_primary_image?(file) ->
          %{acc | primary_image: file}

        is_publishable_media?(file) ->
          %{acc | images: [file | acc.images]}

        is_remote_link?(file) ->
          %{acc | links: [file | acc.links]}

        true ->
          # Skip files that don't match any criteria
          acc
      end
    end)
    |> Map.update!(:images, &Enum.reverse/1)
    |> Map.update!(:links, &Enum.reverse/1)
  end

  def split_media_by_type(file) when is_map(file) do
    cond do
      is_primary_image?(file) ->
        %{primary_image: file, images: [], links: []}

      is_publishable_media?(file) ->
        %{primary_image: nil, images: [file], links: []}

      is_remote_link?(file) ->
        %{primary_image: nil, images: [], links: [file]}

      true ->
        %{primary_image: nil, images: [], links: []}
    end
  end

  def split_media_by_type(_), do: %{primary_image: nil, images: [], links: []}

  # Helper to get media_type from nested structure
  defp get_media_type(%{media: %{media_type: media_type}}), do: media_type
  defp get_media_type(%{media_type: media_type}), do: media_type
  defp get_media_type(_), do: nil

  # Helper to get path from nested structure
  defp get_path(%{media: %{path: path}}), do: path
  defp get_path(%{path: path}), do: path
  defp get_path(_), do: nil

  # Match the same logic as ap_publish_activity - include images, audio, video, and non-HTTP documents
  defp is_publishable_media?(file) do
    media_type = get_media_type(file)

    case {media_type, get_path(file)} do
      # Exclude remote HTTP links
      {_, "http" <> _} -> false
      # Include media types that match ap_publish_activity logic
      {"image" <> _, _} -> true
      {"audio" <> _, _} -> true
      {"video" <> _, _} -> true
      # {media_type, _} when is_binary(media_type) -> true
      _ -> false
    end
  end

  # Separate function for remote links
  defp is_remote_link?(file) do
    case {get_path(file), get_media_type(file)} do
      {"http" <> _, _} -> true
      {_, "remote"} -> true
      _ -> false
    end
  end

  ###

  @doc """
  Add an object's media to the AS2 object being prepared for it: the primary image as `image`, and the rest as `attachment` (the media we host first, then the link previews we resolved).

  Appends to `attachment` rather than replacing it, so an object type that puts its own attachments there keeps them.

  Given the `:audience` the object is addressed to (the group's id, from `AdapterUtils.determine_recipients/4`), it also makes a titled thread starter in that group a `Page`, since the types `Page`, `Article` and `Video` are what Mbin files as a thread, where a `Note` becomes a microblog post whatever its `name`. That is the outgoing side of how `Bonfire.Files.Media` takes an incoming `Page` in. Replies, untitled objects and objects with no `:audience` keep their type.
  """
  def ap_merge_media(object, media, opts \\ []) do
    %{primary_image: primary_image, images: images, links: links} = split_media_by_type(media)

    object
    |> Enums.maybe_put("image", ap_publish_activity(primary_image))
    |> Enums.maybe_put(
      "attachment",
      (List.wrap(object["attachment"]) ++ ap_publish_activity(images) ++ ap_publish_link(links))
      |> Enums.filter_empty(nil)
    )
    |> ap_thread_starter_as_page(opts[:audience])
  end

  defp ap_thread_starter_as_page(object, audience) do
    if not is_nil(audience) and object["name"] not in [nil, ""] and is_nil(object["inReplyTo"]),
      do: Map.put(object, "type", "Page"),
      else: object
  end

  # NOTE: AS2 gives an attachment a single `name`, which Mastodon & co. read as the image description, so `Media.media_alt/1` puts the author's alt text there, falling back to the label (a caption, or the original filename) for media that never got alt text.
  def ap_publish_activity(medias) when is_list(medias) do
    Enum.map(medias, &ap_publish_activity/1)
    |> Enums.filter_empty([])
  end

  def ap_publish_activity(%Media{media_type: "image" <> _} = media) do
    %{
      "type" => "Image",
      "mediaType" => media.media_type,
      "url" => origin_url_if_held(media) || permanent_url(Bonfire.Files.ImageUploader, media),
      # always a string, as Mobilizon drops an image whose `name` is not one. Empty rather than a file name, which would be read out as the alt text
      "name" => Media.media_alt(media) || "",
      "blurhash" => Bonfire.Files.Blurred.blurhash_cached(media)
    }
    |> maybe_put_size(media)
    |> maybe_put_dimensions(media)

    # |> debug()
  end

  def ap_publish_activity(%Media{media_type: "audio" <> _} = media) do
    %{
      "type" => "Audio",
      "mediaType" => media.media_type,
      "url" => origin_url_if_held(media) || permanent_url(Bonfire.Files.DocumentUploader, media),
      "name" => Media.media_alt(media)
    }
    |> maybe_put_size(media)
  end

  def ap_publish_activity(%Media{media_type: "video" <> _} = media) do
    %{
      "type" => "Video",
      "mediaType" => media.media_type,
      "url" => origin_url_if_held(media) || permanent_url(Bonfire.Files.DocumentUploader, media),
      "name" => Media.media_alt(media)
    }
    |> maybe_put_size(media)
    |> maybe_put_dimensions(media)
  end

  def ap_publish_activity(%Media{path: "http" <> _}) do
    #  skip remote links/docs
    nil
  end

  def ap_publish_activity(%Media{} = media) do
    %{
      "type" => "Document",
      "mediaType" => media.media_type,
      "url" => origin_url_if_held(media) || permanent_url(Bonfire.Files.DocumentUploader, media),
      "name" => Media.media_alt(media)
    }
    |> maybe_put_size(media)
  end

  def ap_publish_activity(other) do
    debug(other, "Skip unrecognised media")
    nil
  end

  @doc """
  The stored sizes of an image, for a list of `url`s of an attachment (sending several sizes): `%{url, media_type, width, height, size}` of the row's own file, then of each version file listed in its locator (`max`, any extra size), largest first. A version that is the row's own file (a `max` of a small upload) is listed once, and the versions another definition added (`<definition>:<version>`) are listed when that definition is a fit one (a post image or emoji: the whole picture resized) and not when it is a crop one (an icon or banner cut). An entry with the same URL as another is listed once. Limits: a crop version is never listed, even where its size would suit a receiver; the row's own entry is the file of the definition the row was made for, so a banner used as a post image lists both its own file and the post image's file, while `ap_publish_activity/1` sends only the post image's; and an entry has no size where the row records none (media from before it did).

  The others are read from the locator, so nothing is queried.
  """
  def stored_versions_list(%Media{file: %Entrepot.Locator{} = locator} = media) do
    own =
      %{
        "url" => origin_url_if_held(media) || permanent_url(media_module(media), media),
        "mediaType" => media.media_type
      }
      |> maybe_put_size(media)
      |> maybe_put_dimensions(media)
      |> then(
        &%{
          url: &1["url"],
          media_type: &1["mediaType"],
          width: &1["width"],
          height: &1["height"],
          size: &1["size"]
        }
      )

    others =
      for {key, _id} <- stored_versions(locator, media_module(media)),
          is_map(version = locator.metadata[key] || locator.metadata[to_string(key)]),
          sized_version?(key) do
        %{
          url: permanent_url(nil, media, key),
          media_type: version["mediaType"],
          width: version["width"],
          height: version["height"],
          size: version["size"]
        }
      end

    # on the same URL the version's entry wins (it has that file's own size)
    (others ++ [own])
    |> Enum.uniq_by(& &1.url)
    |> Enum.sort_by(&(-((&1.width || 0) * (&1.height || 0))))
  end

  def stored_versions_list(_media), do: []

  # a version of this row's own definition (no `:` in its key), or one another definition added (`<short_name>:<version>`) when that one is a fit definition
  defp sized_version?(key) do
    case String.split(to_string(key), ":", parts: 2) do
      [_version] -> true
      [short_name, _version] -> Bonfire.Files.MaxVersion.fit_short_name?(short_name)
    end
  end

  # the size in bytes of the file we serve, so a receiver can refuse an oversized one before fetching it. Left out where it is 0 or nil (unknown, as remote media store it), and for media from before the size recorded was that of the stored file (see `converted_file_info/2`)
  defp maybe_put_size(map, %Media{id: id, size: size})
       when is_integer(size) and size > 0 do
    if stored_since_cutoff?(id),
      do: Map.put(map, "size", size),
      else: map
  end

  defp maybe_put_size(map, _media), do: map

  # the pixels of the file we serve (see `Bonfire.Files.Media.metadata/1`), so a receiver can reserve its room. Left out for media from before they were recorded after the transformations
  defp maybe_put_dimensions(map, %Media{id: id} = media) do
    with true <- stored_since_cutoff?(id),
         %{"width" => width, "height" => height}
         when is_integer(width) and is_integer(height) and width > 0 and height > 0 <-
           Media.metadata(media) do
      Map.merge(map, %{"width" => width, "height" => height})
    else
      _ -> map
    end
  end

  defp stored_since_cutoff?(id),
    do: Bonfire.Common.Settings.IdCutoffs.after?(:media_stored_size_since, id)

  @doc """
  Prepare a link-preview `Media` (one that points at a remote URL rather than an uploaded file) as an AS2 `Link` attachment, as FEP-8967 has it: the `Link` carries its `href` and its title as `name` (as AS2's own `Link` does), and what we resolved for the link (title, description, cover image, author, and `type`, which says whether the page plays: `Video`, `Audio` or `Page`) goes in its `preview`.

  These are skipped by `ap_publish_activity/1`, which only handles media we host.
  """
  def ap_publish_link(medias) when is_list(medias) do
    Enum.map(medias, &ap_publish_link/1)
    |> Enums.filter_empty([])
  end

  def ap_publish_link(%Media{} = media) do
    case origin_url_if_held(media) || Common.Media.media_url(media) do
      "http" <> _ = url ->
        %{
          "type" => "Link",
          "mediaType" => media.media_type,
          "href" => url,
          "name" => Media.media_label(media),
          "preview" => ap_link_preview(media)
        }
        |> Enums.filter_empty(%{})

      other ->
        debug(other, "Skip link with no remote URL")
        nil
    end
  end

  def ap_publish_link(other) do
    debug(other, "Skip unrecognised link")
    nil
  end

  # a link's FEP-8967 `preview`: its `type` is `Video` or `Audio` when the page plays, so a receiver fetches the player from the provider, else `Page`
  defp ap_link_preview(%Media{metadata: metadata} = media) do
    %{
      "type" => Media.player_type(media) || "Page",
      "name" => Media.media_label(media),
      "summary" => Media.description(media),
      "image" => ap_image_object(Media.preview_image_url(media)),
      "attributedTo" =>
        %{
          "name" => e(metadata, "oembed", "author_name", nil),
          "url" =>
            case e(metadata, "oembed", "author_url", nil) do
              "http" <> _ = author_url -> %{"href" => author_url}
              _ -> nil
            end
        }
        |> Enums.filter_empty(nil)
    }
    |> Enums.filter_empty(nil)
  end

  @doc "Wrap a cover image URL as an AS2 `Image`, so a receiver has something to render without fetching the origin."
  def ap_image_object(url) when is_binary(url) and url != "" do
    %{"type" => "Image", "url" => url}
  end

  def ap_image_object(_), do: nil

  def ap_transform_url(urls, target_host, target_actor_ids) when is_list(urls) do
    Enum.map(urls, &ap_transform_url(&1, target_host, target_actor_ids))
  end

  def ap_transform_url(attachment, target_host, [target_actor_id]) do
    ap_transform_url(attachment, target_host, target_actor_id)
  end

  def ap_transform_url(attachment, target_host, more_than_one) when is_list(more_than_one) do
    ap_transform_url(attachment, target_host, nil)
  end

  def ap_transform_url(attachment, target_host, target_actor_id)
      when is_binary(target_actor_id) or is_binary(target_host) do
    rewrite = fn url ->
      target = Base.url_encode64(target_actor_id || target_host)
      String.replace(url, "/files/redir/", "/files/redir/f/#{target}/")
    end

    cond do
      is_map(attachment) and is_binary(attachment["href"]) ->
        %{attachment | "href" => rewrite.(attachment["href"])}

      is_map(attachment) and is_binary(attachment["url"]) ->
        %{attachment | "url" => rewrite.(attachment["url"])}

      is_binary(attachment) ->
        rewrite.(attachment)

      true ->
        attachment
    end
  end

  # no target host or actor ID to encode, return attachment unchanged
  def ap_transform_url(attachment, _target_host, _target_actor_id), do: attachment

  @doc "Create or retrieve a Media record for a remote URL without downloading the file. Anything but an `http(s)` URL is refused, since `upload/5` would read it as a path on this server, and this is what remote data (an incoming object's attachments, a remote actor's icon) goes through."
  def save_url_as_media(creator, url, attrs \\ %{}, module \\ nil) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and host not in [nil, ""] ->
        module = module || definition_module(nil, attrs)

        upload(module, creator, url, Map.put_new(attrs, :client_name, url),
          skip_fetching_remote: true
        )

      _ ->
        warn(url, "Not a remote URL, refusing to read it as a local file")
        {:error, :not_a_remote_url}
    end
  end

  @doc """
  The Media for an incoming AS2 object: its `attachment`s, with its `image`/`icon` as the primary image.

  A `Video` also gets its own id unfurled. Peertube may carry nothing playable or embeddable in its AS2 (it depends on the encoding status), so the player details have to be discovered from the page rather than trusted from the attachments, which is what `Media.maybe_fetch_and_save/3` does and `ap_receive_attachments/3` deliberately does not.
  """
  def ap_receive_media(creator, %{} = object) do
    attachments =
      ap_receive_attachments(
        creator,
        e(object, "image", nil) || e(object, "icon", nil),
        List.wrap(e(object, "attachment", []))
      )
      |> List.wrap()

    attachments ++ video_oembed(creator, object)
  end

  def ap_receive_media(_creator, _object), do: []

  defp video_oembed(creator, object) do
    if "Video" in List.wrap(e(object, "type", nil)) do
      Media.maybe_fetch_and_save(creator, e(object, "id", nil))
      |> List.wrap()
    else
      []
    end
  end

  @doc """
  Media for the attachments of an incoming AS2 object: `attachments` is one or a list of them, and the second argument is the primary image (an attachment or its URL), or `true`/`false` to say whether `attachments` are primary images.

  Each file is kept as a link to its origin: nothing is downloaded here (a `Link` with no text is unfurled). Its type is its `mediaType`, else the one its extension gives. An `Image`, `Video` or `Audio` with neither is `image/*`, `video/*` or `audio/*`, and gets its real type if its file is stored here (see `cache_remote/2`).

  Limit: what a URL answers is only checked when the file is fetched, so a link whose file is never stored here (eg. public media that stays at its origin) keeps the kind the sender said, even if the URL is not such a file, and one refused at the fetch stays a link.
  """
  def ap_receive_attachments(creator, primary_image, attachments)
      when is_binary(primary_image) or is_map(primary_image) do
    attachments = List.wrap(attachments)

    if Enum.any?(attachments, &link_attachment?/1) do
      # a thumbnail sent beside a link is that link's preview, not a picture of its own: Lemmy sends a link post's that way. Kept as the FEP-8967 `preview.image`, which a card shows when our own unfurl finds no image
      attachments
      |> Enum.map(&maybe_put_link_preview_image(&1, primary_image))
      |> then(&ap_receive_attachments(creator, false, &1))
    else
      [
        ap_receive_attachments(creator, true, primary_image),
        ap_receive_attachments(creator, false, attachments)
      ]
      |> List.flatten()
      |> Enums.filter_empty([])
    end
  end

  def ap_receive_attachments(creator, primary_image?, attachments) when is_list(attachments),
    do:
      attachments
      |> Enum.map(&ap_receive_attachments(creator, primary_image?, &1))
      |> List.flatten()
      |> Enums.filter_empty([])

  def ap_receive_attachments(
        %{character: %{peered: %{canonical_uri: actor_url}}} = creator,
        _primary_image?,
        %{"name" => "Live stream preview", "url" => _gif_url}
      ) do
    # special case for owncast stream
    # TODO: a better way?
    Bonfire.Files.Media.maybe_fetch_and_save(creator, actor_url)
  end

  def ap_receive_attachments(creator, primary_image?, %{"url" => urls} = attachment)
      when is_list(urls) do
    attachment = Map.drop(attachment, ["url"])

    urls
    |> Enum.map(fn
      %{} = url ->
        ap_receive_attachments(creator, primary_image?, merge_attachment_url(attachment, url))

      url when is_binary(url) ->
        ap_receive_attachments(creator, primary_image?, Map.merge(attachment, %{"href" => url}))

      other ->
        error(other, "unexpected url data")
        nil
    end)
    |> List.flatten()
    |> Enums.filter_empty([])
  end

  def ap_receive_attachments(creator, primary_image?, %{"url" => %{} = url} = attachment) do
    ap_receive_attachments(
      creator,
      primary_image?,
      Map.drop(attachment, ["url"]) |> merge_attachment_url(url)
    )
  end

  def ap_receive_attachments(creator, primary_image?, url) when is_binary(url) do
    ap_receive_attachments(creator, primary_image?, %{"href" => url})
  end

  def ap_receive_attachments(creator, primary_image?, %{} = attachment) do
    # debug(creator)
    debug(attachment, "handle attachment")

    url = e(attachment, "href", nil) || e(attachment, "url", nil)
    type = ap_attachment_media_type(attachment, url)

    module =
      if(attachment["type"] == "Link",
        do: Bonfire.Files.DocumentUploader,
        else: definition_module(%{media_type: type})
      )

    metadata = ap_attachment_metadata(attachment, primary_image?)

    with nil <- maybe_unfurl_link_attachment(creator, url, attachment, metadata),
         module when is_atom(module) and not is_nil(module) <- module,
         {:ok, uploaded} <-
           save_url_as_media(
             creator,
             url,
             %{
               media_type: type,
               client_name: url,
               metadata: metadata
             },
             module
           )
           |> debug("added attachment") do
      uploaded
    else
      %Media{} = unfurled ->
        unfurled

      list when is_list(list) ->
        list
        |> Enum.map(fn
          {:ok, uploaded} ->
            uploaded

          _e ->
            warn("Could not upload one of the files")
            nil
        end)

      e ->
        error(e, "Could not upload file")
        debug(url)
        nil
    end
  end

  def ap_receive_attachments(_creator, _, nil) do
    nil
  end

  def ap_receive_attachments(_creator, _, attachment) do
    error(attachment, "Dunno how to handle this")
    nil
  end

  # An attachment's `url` is itself an AS2 `Link` object, so folding it in must not let its `"type" => "Link"` stand in for the attachment's own type — that would turn every `Document`/`Image` into a link and route it to the wrong uploader.
  defp merge_attachment_url(attachment, %{} = url) do
    Map.merge(url, attachment)
  end

  # the `media_type` of an incoming attachment: its `mediaType` when given; for a `Link` without one, `link` when it's named (a link preview), else the type its file's extension gives, else `remote` (eg. a Bluesky blob); otherwise its ActivityStreams type
  defp ap_attachment_media_type(%{"mediaType" => media_type}, _url)
       when is_binary(media_type) and media_type != "",
       do: media_type

  defp ap_attachment_media_type(%{"type" => "Link"} = attachment, url) do
    if link_text?(attachment), do: "link", else: media_type_from_path(url) || "remote"
  end

  # an `Image`, `Video`, `Audio` or `Document` with no `mediaType`: the type its file's extension gives, so it gets the uploader for that type. Without one (eg. a Bluesky blob), an `Image`, `Video` or `Audio` is of its kind, with the exact type left to the fetch of the file. Anything else keeps its ActivityStreams type (which no uploader takes, so it isn't saved)
  defp ap_attachment_media_type(attachment, url),
    do: media_type_from_path(url) || media_type_of_kind(attachment["type"]) || attachment["type"]

  defp media_type_of_kind("Image"), do: "image/*"
  defp media_type_of_kind("Video"), do: "video/*"
  defp media_type_of_kind("Audio"), do: "audio/*"
  defp media_type_of_kind(_), do: nil

  defp media_type_from_path(url) when is_binary(url) do
    case URI.parse(url).path do
      path when is_binary(path) ->
        case MIME.from_path(path) do
          "application/octet-stream" -> nil
          media_type -> media_type
        end

      _ ->
        nil
    end
  end

  defp media_type_from_path(_), do: nil

  @doc """
  Media for an AS2 attachment whose file we already hold, such as a picture inside an account archive: `path` is stored on our server, and the attachment gives what a remote one would (alt text, media type).

  The path must come from the importer's own staged dir, never from remote data: `upload/5` reads whatever path it's given from our disk, which is why `ap_receive_attachments/3` refuses anything but an `http(s)` URL.
  """
  def ap_receive_local_attachment(creator_or_context, path, %{} = attachment)
      when is_binary(path) do
    type = attachment["mediaType"] || attachment["type"]

    case definition_module(%{media_type: type}) do
      module when is_atom(module) and not is_nil(module) ->
        upload(module, creator_or_context, path, %{
          media_type: type,
          client_name: Path.basename(path),
          metadata: ap_attachment_metadata(attachment, false)
        })

      other ->
        error(other, "No uploader for this attachment's media type")
    end
  end

  # what an attachment says about its file, kept on the Media whether the file is remote or one we hold
  defp ap_attachment_metadata(attachment, primary_image?) do
    attachment
    |> Map.drop(["name", "summary", "type", "mediaType", "href", "url"])
    |> ap_attachment_name(attachment)
    |> Enums.maybe_put(:primary_image, primary_image?)
    |> Enums.maybe_put(:source_type, "activitypub")

    #  |> Enums.maybe_put(:duration, attachment["duration"])
    #  |> Enums.maybe_put(:width, attachment["width"])
    #  |> Enums.maybe_put(:height, attachment["height"])
    #  |> Enums.maybe_put(:blurhash, attachment["blurhash"])
  end

  @doc "Whether an AS2 attachment is a link, which FEP-8967 says to show as an attached link card rather than a file."
  def link_attachment?(%{"type" => "Link"}), do: true
  def link_attachment?(_), do: false

  @doc "Whether a link attachment came with text of its own: a `name`, or a FEP-8967 `preview` with a `name` or `summary`. A link that has text is shown with it rather than unfurled. A `name` that is only a URL is not text of its own (Gancio names an online event's link with the link itself)."
  def link_text?(attachment) do
    Enum.any?(
      [
        link_name(attachment),
        e(attachment, "preview", "name", nil),
        e(attachment, "preview", "summary", nil)
      ],
      &(is_binary(&1) and String.trim(&1) != "")
    )
  end

  # a link's `name`, unless it is only a URL, which is no title
  defp link_name(attachment) do
    case e(attachment, "name", nil) do
      name when is_binary(name) -> if not Bonfire.Common.URIs.url_only?(name), do: name
      _ -> nil
    end
  end

  # the `name` of a link's FEP-8967 `preview`, unless it is only a URL
  defp link_preview_name(attachment) do
    case e(attachment, "preview", "name", nil) do
      name when is_binary(name) -> if not Bonfire.Common.URIs.url_only?(name), do: name
      _ -> nil
    end
  end

  defp maybe_put_link_preview_image(%{"type" => "Link"} = attachment, image) do
    Map.update(attachment, "preview", %{"image" => image}, fn
      %{} = preview -> Map.put_new(preview, "image", image)
      other -> other
    end)
  end

  defp maybe_put_link_preview_image(attachment, _image), do: attachment

  # a link that came with no text, or whose FEP-8967 `preview` says it plays (`Video` or `Audio`), gets our own preview, so a player comes from its provider and never from what was sent; what was sent (eg. the thumbnail in `preview`) is kept under it as the fallback. Returns nil when there's nothing to unfurl or the unfurl found nothing, so the caller saves the bare link instead
  defp maybe_unfurl_link_attachment(creator, url, %{"type" => "Link"} = attachment, metadata)
       when is_binary(url) do
    if not link_text?(attachment) or e(attachment, "preview", "type", nil) in ["Video", "Audio"] do
      case Media.maybe_fetch_and_save(creator, url, extra: metadata) do
        %Media{} = media -> media
        _ -> nil
      end
    end
  end

  defp maybe_unfurl_link_attachment(_creator, _url, _attachment, _metadata), do: nil

  # AS2 gives an attachment one `name`, but it means different things by type: on a `Link` (a link preview) it titles the linked page, while on media it describes what the media shows, which is what Mastodon & co. put in their alt text field. Keeping the two apart is what makes remote alt text usable as alt text.
  defp ap_attachment_name(metadata, %{"type" => "Link"} = attachment) do
    metadata
    # not a URL-only name: the label is read before the unfurled title, so it would hide it. A FEP-8967 `preview` has the card's title, description and image, and wins; the `Link`'s own `name`, `summary` and `image` (what AS2's `Link` and older senders have) are the fallback
    |> Enums.maybe_put("label", link_preview_name(attachment) || link_name(attachment))
    |> Enums.maybe_put(
      "description",
      e(attachment, "preview", "summary", nil) || attachment["summary"]
    )
    |> Enums.maybe_put("image", e(attachment, "preview", "image", nil) || attachment["image"])
  end

  defp ap_attachment_name(metadata, attachment) do
    Enums.maybe_put(metadata, "alt", attachment["name"])
  end

  def normalise_size(size, default \\ 8)

  def normalise_size(none, default) when is_nil(none) or none == 0 do
    normalise_size(default, 8)
  end

  def normalise_size(size, _default) when is_number(size) do
    size * 1_000_000
  end

  def normalise_size(size, default) do
    Types.maybe_to_float(size, default)
    |> normalise_size(default)
  end

  # TODO: a page whose JSON-LD `@type` is a schema.org `Place` (or a subtype) could become a geolocation from its `geo` or `address`
  @doc """
  The `media_type` of a link preview, from the metadata fetched for its `url`, in this order:
  - `"audio/embed"` or `"video/embed"` for a page with a player we can embed (`Media.player_type/1`; audio when its host is in the `audio_embed_hosts` config);
  - `"research"` for a paper;
  - `"document/embed"` for a page on one of the `document_embed_hosts`;
  - a file's own type, for a link to a file;
  - `"link"` for an article, whatever else it mentions;
  - the kind of thing the page is about, from its JSON-LD type (the `link_kinds` config: `book`, `profile`, `event`, `recipe`, `place`, `product`) or else its Open Graph type (`link_kinds_open_graph`);
  - else `"link"`.

  The page's own Open Graph or oEmbed type stays in the metadata.
  """
  def link_type(url, meta) do
    # the fetch gives atom keys for each source, and a stored row string keys
    meta_strings = Bonfire.Common.Enums.stringify_keys(meta || %{}, true)

    cond do
      player = Media.player_type(meta_strings) ->
        if player == "Audio" or host_in?(url, :audio_embed_hosts),
          do: "audio/embed",
          else: "video/embed"

      is_research?(url, meta_strings) ->
        "research"

      host_in?(url, :document_embed_hosts) ->
        "document/embed"

      # a link to a file, not a web page: what the response says it is
      type = Media.file_content_type(meta || %{}) ->
        type

      Media.article_page?(meta_strings) ->
        "link"

      kind = link_kind(meta_strings) ->
        kind

      true ->
        "link"
    end
  end

  @doc "Every `media_type` a link preview can be stored with: the kinds `link_type/2` gives a page, and the Open Graph types previews were stored with before it, for rows not yet typed again. A link preview is shown as a card, never as an attachment."
  def link_preview_types do
    ["link" | Keyword.keys(link_kinds()) |> Enum.map(&to_string/1)] ++
      ["website", "article", "url", "URL"]
  end

  @doc "Whether a `media_type` is one a link preview is stored with (`link_preview_types/0`)."
  def link_preview_type?(media_type), do: media_type in link_preview_types()

  # TODO: a `LocalBusiness` (Restaurant, Museum…) is both an Organization and a Place in schema.org, so the first kind listed wins and it's a `profile`: decide whether it should be a `place`
  defp link_kinds, do: Config.get([__MODULE__, :link_kinds], [])

  # the first kind whose schema.org types list one of the page's JSON-LD types, else the first whose Open Graph types list the page's (`research` is decided before, with a paper's other signs)
  defp link_kind(meta) do
    json_ld = e(meta, "json_ld", nil)
    og_type = e(meta, "facebook", "type", nil)

    Enum.find_value(link_kinds(), fn {kind, types} ->
      if kind != :research and Media.json_ld_type?(json_ld, types), do: to_string(kind)
    end) ||
      Enum.find_value(Config.get([__MODULE__, :link_kinds_open_graph], []), fn {kind, og_types} ->
        if og_type in og_types, do: to_string(kind)
      end)
  end

  # a host listed in the config under `key`, or one under it (`spotify.com` covers `open.spotify.com`); an entry without a dot (eg. `funkwhale`) matches anywhere in the host
  defp host_in?(url, key) do
    case URI.parse(url || "") do
      %URI{host: host} when is_binary(host) and host != "" ->
        host = String.downcase(host)

        Config.get([__MODULE__, key], [])
        |> Enum.any?(fn entry ->
          if String.contains?(entry, "."),
            do: host == entry or String.ends_with?(host, "." <> entry),
            else: String.contains?(host, entry)
        end)

      _ ->
        false
    end
  end

  def is_research?(url, meta) do
    # Check JSON-LD (handle both single object and array)
    # Otherwise delegate to relevant extension if available
    e(meta, "oembed", "DOI", nil) ||
      e(meta, "other", "citation_doi", nil) ||
      Media.json_ld_type?(e(meta, "json_ld", nil), link_kinds()[:research] || []) ||
      Utils.maybe_apply(Bonfire.OpenScience, :is_research?, [url, meta], fallback_return: false)
  end
end
