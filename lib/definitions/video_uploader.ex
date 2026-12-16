# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.VideoUploader do
  @doc """
  Uploader for smaller image icons, usually used as avatars.

  TODO: Support resizing.
  """

  use Bonfire.Files.Definition

  @versions [:default, :thumbnail]

  # a video with no location is stored as it is, with its other metadata; one that has a location is stripped without encoding it again, where `ffmpeg` is available (else it is stored as it is). What is stored is checked again for a location, and the upload refused if it still has one
  def transform(:default, {%{path: path, file_name: filename}, scope}) do
    # TODO: do the conversion async (eg. in an Oban queue)
    # if not String.ends_with?(filename, [".mp4", ".webm", ".ogv", ".ogg"]) do
    #   # ^ just assume these are browser-supported for now
    #   Bonfire.Files.MediaEdit.video_convert(filename)
    #   # TODO: change mime type of Media to match
    # else
    if is_binary(path) and is_nil(Bonfire.Files.LocationMetadata.find(path)) do
      debug(filename, "no location in the video, left as it is")
      :noaction
    else
      Bonfire.Files.MediaEdit.video_strip(scope) || :noaction
    end

    # end
  end

  def transform(:thumbnail, {%{file_name: "http" <> _ = filename}, _scope}) do
    debug(filename, "do not extract thumbnail from url")
    :skip
  end

  def transform(:thumbnail, {%{file_name: filename}, scope}) do
    debug(filename, "transform")

    scrub_seconds =
      Settings.get([Bonfire.Files, :video, :scrub, :seconds], 10,
        scope: scope,
        name: l("Video thumbnail generation scrubbing"),
        unit: "seconds"
      )

    scrub_percent =
      Settings.get([Bonfire.Files, :video, :scrub, :percent], 15,
        scope: scope,
        name: l("Video thumbnail generation scrubbing"),
        unit: "%"
      )

    scrub_frames = nil
    max_size = "#{max_width(scope)}x#{max_height(scope)}"

    Bonfire.Files.MediaEdit.thumbnail_video(filename, max_size,
      seconds: scrub_seconds,
      frames: scrub_frames,
      percent: scrub_percent
    )
    |> debug() ||
      :skip
  end

  # small timeout, enough only for small videos (need to refactor to convert videos async instead)
  def transform_timeout, do: 30_000

  def max_width(_scope \\ nil),
    do:
      Config.declare_and_get(
        [
          category: :image_sizes,
          order: 8,
          name: l("Maximum width of video thumbnails"),
          unit: l("pixels"),
          description: l("The width that the thumbnail generated for a video is resized to fit."),
          scopes: [:instance],
          access: [read: :edit],
          type: :integer,
          min: 1
        ],
        [Bonfire.Files, :max_sizes, :video, :width],
        644
      )

  def max_height(_scope \\ nil),
    do:
      Config.declare_and_get(
        [
          category: :image_sizes,
          order: 9,
          name: l("Maximum height of video thumbnails"),
          unit: l("pixels"),
          description:
            l("The height that the thumbnail generated for a video is resized to fit."),
          scopes: [:instance],
          access: [read: :edit],
          type: :integer,
          min: 1
        ],
        [Bonfire.Files, :max_sizes, :video, :height],
        362
      )

  def prefix_dir() do
    "videos"
  end

  @impl true
  def allowed_media_types do
    Bonfire.Common.Config.get_ext(
      :bonfire_files,
      # allowed types for this definition
      [__MODULE__, :allowed_media_types],
      # fallback 
      [
        "video/mp4",
        "video/webm"
      ]
    )
  end

  @impl true
  def max_file_size do
    Files.normalise_size(
      Config.declare_and_get(
        [
          category: :upload_limits,
          order: 2,
          name: l("Maximum file size of video uploads"),
          description: l("The limit for each video a member uploads."),
          scopes: [:instance],
          access: [read: :edit],
          type: :integer,
          min: 1,
          unit: "MB"
        ],
        [:bonfire_files, :max_user_video_file_size],
        20,
        default_from_env: "UPLOAD_LIMIT_VIDEOS"
      ),
      # MB
      20
    )
  end
end
