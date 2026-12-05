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

  @doc """
  Media, one row each, with the activities that reach them, as a query for the caller to run with its repo (`bonfire_social` builds its media feeds on it, as `bonfire_files` is an optional dependency there).

  `qualifying_activities_query` selects the activities as `%{id: activity_id, object_id: ...}` (and any metrics the caller adds). The media are bound as `:main_object` and the activities as `:per_media_subquery`, grouped by media, with the virtual fields `object_count` and `newest_activity_id` selected.
  """
  def aggregated_by_activities(qualifying_activities_query) do
    # Start from Media table and join the qualifying activities, each with the media it reaches
    from(media in Media,
      as: :main_object,
      inner_join: per_media_subquery in subquery(with_media_ids(qualifying_activities_query)),
      as: :per_media_subquery,
      on: per_media_subquery.media_id == media.id,
      # Group by media path (URL) and id
      group_by: [media.path, media.id],
      # Select into Media struct with virtual fields
      select: %{
        media
        | # Virtual fields - always include these for display/postload
          object_count:
            selected_as(count(per_media_subquery.object_id, :distinct), :object_count),
          newest_activity_id: selected_as(max(per_media_subquery.id), :newest_activity_id)

          #  Do we need these? should at least have a limit on the array size:
          # activity_ids: fragment("array_agg(DISTINCT ?)", activity.id),
          # sharer_ids: fragment("array_agg(DISTINCT ?)", a.subject_id)
      }
    )
  end

  # An activity reaches media in two ways: its object has them attached (a `Bonfire.Files` row keyed by the object, pointing to the media), or its object is the media. One arm per way, each an equality join that an index serves, instead of one join with an OR across both tables, which no index can serve (Postgres then merge-joined every media row once per activity). The second arm keeps only media attached somewhere, as the OR join did, which required a `Bonfire.Files` row for every media.
  defp with_media_ids(qualifying_activities_query) do
    qualifying = subquery(qualifying_activities_query)

    via_attachment =
      from(per_activity in qualifying,
        inner_join: files in Bonfire.Files,
        on: files.id == per_activity.id,
        select: merge(per_activity, %{media_id: files.media_id})
      )

    from(per_activity in qualifying,
      inner_join: media in Media,
      as: :media_itself,
      on: media.id == per_activity.id,
      where:
        exists(
          from(files in Bonfire.Files,
            where: files.media_id == parent_as(:media_itself).id,
            select: 1
          )
        ),
      select: merge(per_activity, %{media_id: media.id})
    )
    |> union_all(^via_attachment)
  end

  @doc """
  The ids of the media (bound as `:media`) that meet `condition` (a dynamic), newest first by default, as a query for the caller to run with its repo.

  Options: `:limit` (required), `:offset`, `:order` (`:asc` or `:desc`, the order the ids are scanned in) and `:after_id`, which leaves out the media up to that id in that order.
  """
  def candidate_ids(condition, opts) do
    order = Keyword.get(opts, :order, :desc)

    from(media in Media,
      as: :media,
      where: ^condition,
      select: media.id,
      limit: ^Keyword.fetch!(opts, :limit)
    )
    |> then(fn query ->
      case Keyword.get(opts, :offset, 0) do
        0 -> query
        offset -> offset(query, ^offset)
      end
    end)
    |> order_by([media: media], [{^order, media.id}])
    |> beyond_id(order, opts[:after_id])
  end

  defp beyond_id(query, _order, nil), do: query
  defp beyond_id(query, :desc, id), do: where(query, [media: media], media.id < ^id)
  defp beyond_id(query, :asc, id), do: where(query, [media: media], media.id > ^id)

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
