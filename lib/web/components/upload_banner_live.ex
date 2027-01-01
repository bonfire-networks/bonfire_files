defmodule Bonfire.Files.Web.UploadBannerLive do
  use Bonfire.UI.Common.Web, :stateful_component

  prop src, :string, default: nil
  prop object, :any, default: nil
  prop boundary_verb, :atom, default: :edit
  prop set_field, :any, default: nil
  prop set_fn, :any, default: nil

  @doc "Called with the kind of upload (`:banner`) and whether a file is on its way, whenever that may have changed, eg. for a page to wait for it before leaving."
  prop uploading_fn, :any, default: nil

  # options passed to the upload, as a map (a keyword list does not go through the props of a Surface component), eg. `%{metadata_check: :location}` (see `Bonfire.Files.ServingSize.keep/4`); none are set by default
  prop upload_opts, :any, default: %{}
  prop accept, :any, default: nil
  # prop uploads, :any, default: nil

  @doc "A small preview with a button beside it, for a row of a settings group, rather than a wide area to drop a file on."
  prop compact, :boolean, default: false

  @doc "Only a camera button on the banner itself, all of which can be pressed, for where it is changed in place: no text over it. `container_class` gives it its shape."
  prop camera_button, :boolean, default: false

  prop container_class, :css_class,
    default: ["relative rounded-box flex justify-center px-6 py-10 bg-center bg-cover h-[200px]"]

  prop label_class, :css_class,
    default: [
      "absolute inset-0 flex flex-col items-center justify-center w-full h-full text-sm font-medium text-white rounded-box cursor-pointer bg-black/50 hover:bg-black/70"
    ]

  # prop label_class, :css_class, default: ["absolute inset-0 flex flex-col items-center justify-center w-full h-full text-sm font-medium text-white transition duration-150 ease-in-out rounded-box opacity-0 cursor-pointer bg-base-100 bg-opacity-40 hover:opacity-60 focus-within:opacity-60"]

  def update(assigns, socket) do
    accept =
      e(assigns, :accept, nil) ||
        Config.get_ext(
          :bonfire_files,
          [Bonfire.Files.BannerUploader, :allowed_media_extensions],
          ~w(.jpg .png)
        )

    {:ok,
     socket
     |> assign(
       trigger_submit: false,
       uploaded_files: []
     )
     |> assign(assigns)
     |> Bonfire.Files.LiveHandler.maybe_allow_upload(:banner,
       accept: accept,
       # make extensions & size configurable
       max_file_size: Bonfire.Files.BannerUploader.max_file_size(),
       max_entries: 1,
       auto_upload: true,
       progress: &handle_progress/3
     )}
  end

  def handle_progress(
        type,
        entry,
        socket
      ),
      do:
        Bonfire.UI.Common.LiveHandlers.handle_progress(
          type,
          entry,
          socket,
          __MODULE__,
          Bonfire.Files.LiveHandler
        )
end
