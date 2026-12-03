# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.Media.Queries do
  import Ecto.Query

  alias Bonfire.Files.Media

  @doc """
  Each copy of a remote media but the earliest of its AP id (`metadata.json_ld.id`), as `%{id: id, ap_id: ap_id}`: a window over the media that hold one, rather than a lookup of the others for each. Used by the data migration that removes the duplicates.
  """
  def duplicate_remote_copies do
    numbered =
      from(m in Media,
        where: not is_nil(fragment("?->'json_ld'->>'id'", m.metadata)),
        select: %{
          id: m.id,
          ap_id: fragment("?->'json_ld'->>'id'", m.metadata),
          copy:
            fragment(
              "row_number() OVER (PARTITION BY ?->'json_ld'->>'id' ORDER BY ?)",
              m.metadata,
              m.id
            )
        }
      )

    from(c in subquery(numbered), where: c.copy > 1, select: %{id: c.id, ap_id: c.ap_id})
  end

  @doc """
  The id of the earliest media (the lowest id) that holds the given AP id in `metadata.json_ld.id`, as a query for the caller to run with its repo.
  """
  def earliest_id_by_ap_id(ap_id) do
    from(m in Media,
      where: fragment("?->'json_ld'->>'id'", m.metadata) == ^ap_id,
      order_by: [asc: m.id],
      limit: 1,
      select: m.id
    )
  end

  def query(Media), do: from(c in Media, as: :content) |> filter(order: [desc: :id])

  def query(filters), do: query(Media, filters)

  def query(q, filters), do: filter(query(q), filters)

  @doc "Filter the query according to arbitrary criteria"
  def filter(query, filter_or_filters)

  def filter(q, filters) when is_list(filters),
    do: Enum.reduce(filters, q, &filter(&2, &1))

  def filter(q, {:deleted, nil}),
    do: where(q, [content: c], is_nil(c.deleted_at))

  def filter(q, {:deleted, :not_nil}),
    do: where(q, [content: c], not is_nil(c.deleted_at))

  def filter(q, {:deleted, false}),
    do: where(q, [content: c], is_nil(c.deleted_at))

  def filter(q, {:deleted, true}),
    do: where(q, [content: c], not is_nil(c.deleted_at))

  def filter(q, {:deleted, {:gte, %DateTime{} = time}}),
    do: where(q, [content: c], c.deleted_at >= ^time)

  def filter(q, {:deleted, {:lte, %DateTime{} = time}}),
    do: where(q, [content: c], c.deleted_at <= ^time)

  def filter(q, {:published, nil}),
    do: where(q, [content: c], is_nil(c.published_at))

  def filter(q, {:published, :not_nil}),
    do: where(q, [content: c], not is_nil(c.published_at))

  def filter(q, {:published, false}),
    do: where(q, [content: c], is_nil(c.published_at))

  def filter(q, {:published, true}),
    do: where(q, [content: c], not is_nil(c.published_at))

  # by field values

  def filter(q, {:id, id}) when is_binary(id),
    do: where(q, [content: c], c.id == ^id)

  def filter(q, {:path, path}) when is_binary(path),
    do: where(q, [content: c], c.path == ^path)

  # any of several paths (eg. the sizes of one remote file), with the same index
  def filter(q, {:path, paths}) when is_list(paths),
    do: where(q, [content: c], c.path in ^paths)

  def filter(q, {:media_type, media_type}) when is_binary(media_type),
    do: where(q, [content: c], c.media_type == ^media_type)

  def filter(q, {:media_type_like, pattern}) when is_binary(pattern),
    do: where(q, [content: c], like(c.media_type, ^pattern))

  def filter(q, {:id, ids}) when is_list(ids),
    do: where(q, [content: c], c.id in ^ids)

  def filter(q, {:creator, id}) when is_binary(id),
    do: where(q, [content: c], c.creator_id == ^id)

  def filter(q, {:creator, ids}) when is_list(ids),
    do: where(q, [content: c], c.creator_id in ^ids)

  def filter(q, {:order, [desc: :id]}) do
    order_by(q, [c], desc: c.id)
  end
end
