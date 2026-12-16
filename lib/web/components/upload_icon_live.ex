defmodule Bonfire.Files.Web.UploadIconLive do
  use Bonfire.UI.Common.Web, :stateful_component

  prop src, :string, default: nil
  prop object, :any, default: nil
  # prop uploads, :any, default: nil
  prop boundary_verb, :atom, default: :edit
  prop set_field, :any, default: nil
  prop set_fn, :any, default: nil
  prop uploader, :any, default: Bonfire.Files.IconUploader

  # options passed to the upload, as a map (a keyword list does not go through the props of a Surface component), eg. `%{metadata_check: :location}` (see `Bonfire.Files.ServingSize.keep/4`); none are set by default
  prop upload_opts, :any, default: %{}
  prop label, :string, default: nil
  prop wrapper_class, :css_class, default: ["flex items-center gap-4"]
  prop label_on_hover, :boolean, default: true

  @doc "Text of the button shown when the label isn't on hover."
  prop button_label, :string, default: nil

  @doc "Show the image but take no file: a disabled `<fieldset>` around it doesn't stop LiveView's drop handler."
  prop read_only, :boolean, default: false

  prop container_class, :css_class,
    default: [
      "relative flex-shrink-0 block size-24 overflow-hidden rounded-md ring-4 ring-base-300"
    ]

  prop label_class, :css_class,
    default: [
      "absolute inset-0 flex items-center justify-center w-full h-full text-sm font-medium text-center text-white transition duration-150 ease-in-out opacity-0 cursor-pointer hover:bg-black/40 bg-base-100/40 hover:opacity-60 focus-within:opacity-60"
    ]

  prop class, :css_class, default: nil
  prop bg_class, :css_class, default: ["rounded-md bg-base-100 h-full"]
  prop opts, :any, default: %{"data-id" => "preview_icon"}

  defp upload_error_to_string(:too_large), do: Bonfire.Fail.get_error_msg(:file_too_large)

  defp upload_error_to_string(:not_accepted),
    do: Bonfire.Fail.get_error_msg(:file_type_not_allowed)

  defp upload_error_to_string(error) when is_atom(error), do: Bonfire.Fail.get_error_msg(error)

  def update(assigns, socket) do
    uploader = e(assigns, :uploader, nil) || Bonfire.Files.IconUploader

    {:ok,
     socket
     |> assign(
       trigger_submit: false,
       uploaded_files: [],
       uploader: uploader
     )
     |> assign(assigns)
     |> allow_upload(:icon,
       accept:
         Config.get_ext(
           :bonfire_files,
           [uploader, :allowed_media_extensions],
           ~w(.jpg .png)
         ),
       # make extensions & size configurable
       max_file_size: uploader.max_file_size(),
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
