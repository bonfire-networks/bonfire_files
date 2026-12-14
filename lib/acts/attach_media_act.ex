defmodule Bonfire.Files.Acts.AttachMedia do
  @moduledoc """
  Saves uploaded files as attachments to the post.

  Act Options:
    * `:changeset` - key in assigns to find changeset, required
    * `:attrs` - epic options key to find the attributes at, default: `:post_attrs`.
    * `:uploads` - epic options key to find the uploaded media objects at, default: `:uploaded_media`.
  """
  use Bonfire.Common.Utils
  alias Bonfire.Epics
  alias Bonfire.Epics.Epic

  alias Bonfire.Files
  alias Ecto.Changeset
  alias Needle.Changesets
  # import Bonfire.Common.Config, only: [repo: 0]
  import Epics
  # import Untangle, only: [error: 2, warn: 1]

  def run(epic, act) do
    cond do
      epic.errors != [] ->
        Epics.smart(epic, act, epic.errors, "Skipping due to epic errors")
        epic

      true ->
        on = Keyword.fetch!(act.options, :on)
        changeset = epic.assigns[on]
        attrs_key = Keyword.get(act.options, :attrs, :post_attrs)
        attrs = Keyword.get(epic.assigns[:options], attrs_key, %{})
        uploads_key = Keyword.get(act.options, :uploads, :uploaded_media)
        current_user = Bonfire.Common.Utils.current_user(epic.assigns[:options])

        case changeset do
          %Changeset{valid?: true} = changeset ->
            uploaded_media =
              ((e(attrs, uploads_key, []) ++
                  e(epic.assigns, uploads_key, []) ++
                  Keyword.get(epic.assigns[:options], uploads_key, []))
               |> List.wrap()
               |> Enum.flat_map(&resolve_media(&1, current_user))) ++
                referenced_media(attrs, current_user)

            if uploaded_media != [] do
              smart(epic, act, uploaded_media, "attach media")

              cast(changeset, uploaded_media)
              |> Epic.assign(epic, on, ...)
            else
              maybe_debug(epic, act, changeset, "Skipping because no media to attach")
              epic
            end

          %Changeset{valid?: false} = changeset ->
            maybe_debug(epic, act, changeset, "invalid changeset")
            epic

          _other ->
            maybe_debug(epic, act, changeset, "Skipping :#{on} due to changeset")
            epic
        end
    end
  end

  def cast(changeset, uploaded_media) when is_map(uploaded_media),
    do: cast(changeset, [uploaded_media])

  def cast(changeset, uploaded_media) when is_list(uploaded_media) do
    debug(uploaded_media, "uploaded_media")

    uploaded_media
    |> Enum.uniq_by(&id/1)
    |> Enum.map(fn
      {:error, e} -> raise Bonfire.Fail, invalid_argument: e
      m -> %{media: m, primary_image: e(m, :primary_image, nil)}
    end)
    |> Changesets.put_assoc(changeset, :files, ...)

    # |> IO.inspect(label: "cs with media")
  end

  # existing media the body names by URL, that the author may see (eg. dragged in from a post): see `Bonfire.Files.InlineMedia.referenced_media/2`
  defp referenced_media(attrs, current_user) when not is_nil(current_user) do
    (e(attrs, :post_content, :html_body, nil) || e(attrs, "post_content", "html_body", nil))
    |> Bonfire.Files.InlineMedia.referenced_media(current_user)
  end

  defp referenced_media(_, _), do: []

  @doc "The Media for an item of `uploaded_media`, as a list: a Media as is, or a map with an `href` saved as a link to that URL (by `current_user`, nothing is downloaded); else none."
  def resolve_media(%Files.Media{} = m, _user), do: [m]

  def resolve_media(%{} = attachment, current_user) when not is_nil(current_user) do
    url = e(attachment, "href", nil) || e(attachment, :href, nil)

    if url do
      case Files.save_url_as_media(current_user, url, %{
             metadata: Map.drop(attachment, ["href", :href])
           }) do
        {:ok, media} -> [media]
        _ -> []
      end
    else
      []
    end
  end

  def resolve_media(_, _), do: []
end
