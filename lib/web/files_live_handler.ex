defmodule Bonfire.Files.LiveHandler do
  use Bonfire.UI.Common.Web, :live_handler

  def handle_event("validate", _params, socket) do
    {:noreply, drop_extra_entries(socket)}
  end

  def handle_progress(:banner = type, entry, socket) do
    do_handle_progress(Bonfire.Files.BannerUploader, type, entry, socket)
  end

  def handle_progress(:icon = type, entry, socket) do
    uploader = e(assigns(socket), :uploader, nil) || Bonfire.Files.IconUploader
    do_handle_progress(uploader, type, entry, socket)
  end

  def handle_progress(:document = type, entry, socket) do
    do_handle_progress(Bonfire.Files.DocumentUploader, type, entry, socket)
  end

  def handle_progress(type, entry, socket) do
    do_handle_progress(Bonfire.Files.ImageUploader, type, entry, socket)
  end

  @doc """
  Whether a file is on its way, given an upload's config (eg. `@uploads.banner`): one that was refused, that failed, that is being replaced, or that has arrived isn't, and neither is one over the limit, as LiveView keeps those but never sends them.

      iex> Bonfire.Files.LiveHandler.uploading?(%{max_entries: 1, errors: [], entries: [%{ref: "0", done?: false, cancelled?: false}]})
      true

      iex> Bonfire.Files.LiveHandler.uploading?(%{max_entries: 1, errors: [], entries: [%{ref: "0", done?: true, cancelled?: false}, %{ref: "1", done?: false, cancelled?: false}]})
      false

      iex> Bonfire.Files.LiveHandler.uploading?(%{max_entries: 1, errors: [{"0", :too_large}], entries: [%{ref: "0", done?: false, cancelled?: false}]})
      false
  """
  def uploading?(upload), do: on_the_way(upload) != []

  @doc "What to say when a file didn't arrive."
  def upload_failed_message, do: l("Your image could not be uploaded. Please try again.")

  @doc "What to say about one of `Phoenix.Component.upload_errors/2`."
  def upload_error_message(:too_large), do: Bonfire.Fail.get_error_msg(:file_too_large)
  def upload_error_message(:not_accepted), do: Bonfire.Fail.get_error_msg(:file_type_not_allowed)
  # the server could not store what arrived, eg. a full disk
  def upload_error_message({:writer_failure, _}), do: upload_failed_message()
  def upload_error_message(error) when is_atom(error), do: Bonfire.Fail.get_error_msg(error)

  @doc "As `Phoenix.LiveView.allow_upload/3`, for a component's `update/2`, which also runs when the page around it changes: that raises while there is a file on its way (or one that was refused), so the upload then stays as it is. Also follows the upload, to tell the page (see `uploading_fn` of the upload components) and the person how it goes."
  def maybe_allow_upload(socket, name, opts) do
    case assigns(socket)[:uploads] do
      %{^name => %{entries: [_ | _]}} ->
        socket

      %{^name => _} ->
        Phoenix.LiveView.allow_upload(socket, name, opts)

      _ ->
        socket
        |> Phoenix.LiveView.allow_upload(name, opts)
        |> Phoenix.LiveView.attach_hook({:follow_upload, name}, :after_render, &follow_upload(&1, name))
    end
  end

  # after each render, as that is the only moment a component gets to see that an upload failed: LiveView then just drops its entry, without calling `handle_progress/3`
  defp follow_upload(socket, name) do
    upload = assigns(socket).uploads[name]
    before = assigns(socket)[:on_the_way] || []

    case on_the_way(upload) do
      ^before ->
        socket

      now ->
        # only the component knows its uploads, so a page that shouldn't be left before they arrive has to be told
        with fun when is_function(fun, 2) <- assigns(socket)[:uploading_fn],
             do: fun.(name, now != [])

        socket = assign(socket, :on_the_way, now)

        # one that arrived is seen as done first, before its entry goes
        if before != [] and upload.entries == [],
          do: assign_flash(socket, :error, upload_failed_message()),
          else: socket
    end
  end

  defp on_the_way(%{entries: entries, errors: errors, max_entries: max}) do
    with_error = Enum.map(errors, &elem(&1, 0))

    for entry <- entries |> Enum.reject(& &1.cancelled?) |> Enum.take(max),
        !entry.done? and entry.ref not in with_error,
        do: entry.ref
  end

  # several files can be dropped even where one is asked for. LiveView keeps those over the limit, which would take the place of the first once it has arrived
  defp drop_extra_entries(socket) do
    extra =
      for {name, %Phoenix.LiveView.UploadConfig{} = upload} <- assigns(socket)[:uploads] || %{},
          entry <- upload.entries |> Enum.reject(& &1.cancelled?) |> Enum.drop(upload.max_entries),
          do: {name, entry.ref}

    if extra == [] do
      socket
    else
      extra
      |> Enum.reduce(socket, fn {name, ref}, socket ->
        Phoenix.LiveView.cancel_upload(socket, name, ref)
      end)
      |> assign_flash(:error, l("Only one image can be used here, so the others were left out."))
    end
  end

  defp do_handle_progress(mod, type, entry, socket) do
    user = current_user_required!(socket)
    object = e(assigns(socket), :object, nil)
    boundary_verb = e(assigns(socket), :boundary_verb, nil) || :edit
    set_field = e(assigns(socket), :set_field, nil)
    set_fn = e(assigns(socket), :set_fn, &set_fallback/5)

    if user &&
         (id(user) == id(object) or
            (object && is_atom(object) && object == :pandora_list) or
            maybe_apply(Bonfire.Boundaries, :can?, [user, boundary_verb, object])) &&
         entry.done? do
      maybe_consume_uploaded_entry(socket, entry, fn %{path: path} = metadata ->
        # debug(metadata, "icon consume_uploaded_entry meta")
        # `consume_uploaded_entry/3` requires an `{:ok, _} | {:postpone, _}` return, so wrap the result (success *or* failure) and unwrap it below, otherwise a failed upload trips LiveView's contract warning instead of reaching our error handling
        {:ok,
         mod.upload(
           user,
           path,
           %{
             client_name: entry.client_name,
             metadata: metadata[entry.ref]
           },
           e(assigns(socket), :upload_opts, nil) || []
         )}

        # |> debug("uploaded")
      end)
      |> case do
        {:ok, %{} = uploaded_media} ->
          # debug(uploaded_media)
          set_fn.(type, object || user, uploaded_media, set_field, socket)

        %{} = uploaded_media ->
          set_fn.(type, object || user, uploaded_media, set_field, socket)

        {:error, %Bonfire.Fail{message: message}} ->
          {:noreply, assign_flash(socket, :error, message)}

        other ->
          # anything else means the upload did not produce media, eg. a storage rejection turned into `{:error, %Ecto.Changeset{}}` by `Attacher.attach/3`
          {:noreply, assign_flash(socket, :error, Bonfire.Common.Errors.error_msg(other))}
      end
    else
      debug("Skip uploading")
      {:noreply, socket}
    end
  end

  def set_fallback(_, _, _, _, socket) do
    {:noreply,
     socket
     |> assign_error("Did not know what to do with the upload because no `set_fn` was provided.")}
  end
end
