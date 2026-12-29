# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.RemoteMediaPresetsTest do
  @moduledoc """
  Where the media of other servers is kept, per scope and kind: the knobs, the presets over them, and the one function that answers for a row.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend

  require Repatch

  alias Bonfire.Common.Config
  alias Bonfire.Files.Media
  alias Bonfire.Files.RemoteMediaPresets

  @scopes [:direct, :non_public, :public]
  @kinds [:image, :video, :audio, :document]

  setup do
    # Config is global: start each test from a clean slate
    Config.put([RemoteMediaPresets, :preset], :default)
    Config.put([RemoteMediaPresets, :values], %{})

    # the database rolls back between tests, the cache of the FASPs does not
    Bonfire.Common.Cache.remove_group(:lists)

    on_exit(fn ->
      Config.put([RemoteMediaPresets, :preset], :default)
      Config.put([RemoteMediaPresets, :values], %{})
      Bonfire.Common.Cache.remove_group(:lists)
    end)

    :ok
  end

  defp row(media_type), do: %Media{media_type: media_type, path: "https://other.local/a"}

  defp row(media_type, size),
    do: %Media{media_type: media_type, path: "https://other.local/a", metadata: %{"size" => size}}

  defp knob(prefix, kind), do: String.to_existing_atom("#{prefix}_#{kind}")

  # the knobs of a scope and a kind: the fallback and max size knobs have no scope
  defp scope_kind_knobs(knobs_or_map) when is_map(knobs_or_map),
    do: Map.take(knobs_or_map, scope_kind_knobs(Map.keys(knobs_or_map)))

  defp scope_kind_knobs(knobs),
    do:
      Enum.filter(
        knobs,
        &(Atom.to_string(&1) |> String.starts_with?(~w(direct_ non_public_ public_)))
      )

  describe "knobs and baseline" do
    test "there is a knob per scope and kind" do
      assert scope_kind_knobs(RemoteMediaPresets.knobs()) |> Enum.sort() ==
               for(scope <- @scopes, kind <- @kinds, do: knob(scope, kind)) |> Enum.sort()

      assert length(scope_kind_knobs(RemoteMediaPresets.knobs())) == 12
    end

    test "there is also a fallback knob and a max size knob per kind, with no scope" do
      assert (RemoteMediaPresets.knobs() -- scope_kind_knobs(RemoteMediaPresets.knobs()))
             |> Enum.sort() ==
               for(prefix <- [:fallback, :max_size], kind <- @kinds, do: knob(prefix, kind))
               |> Enum.sort()

      assert length(RemoteMediaPresets.knobs()) == 20
    end

    test "the baseline falls back to a local copy and sets no size limit" do
      baseline = RemoteMediaPresets.baseline()

      for kind <- @kinds do
        assert baseline[knob(:fallback, kind)] == :local_cache
        assert baseline[knob(:max_size, kind)] == :none
      end
    end

    test "private media is cached here and public media is loaded from its origin (no FASP supports any yet)" do
      baseline = RemoteMediaPresets.baseline()

      for kind <- @kinds do
        assert baseline[knob(:direct, kind)] == :local_cache
        assert baseline[knob(:non_public, kind)] == :local_cache
        assert baseline[knob(:public, kind)] == :origin
      end
    end

    test "the baseline is worked out when read: a FASP that supports public video changes only that knob" do
      Repatch.patch(RemoteMediaPresets, :fasp_supports?, [mode: :local], fn scope, kind ->
        {scope, kind} == {:public, :video}
      end)

      baseline = RemoteMediaPresets.baseline()
      assert baseline.public_video == :fasp_cache
      assert baseline.public_image == :origin
      assert baseline.direct_video == :local_cache
      assert Enum.count(baseline, fn {_, v} -> v == :fasp_cache end) == 1
    end
  end

  describe "normalize_value/2" do
    test "accepts the three values, as atoms or strings" do
      assert RemoteMediaPresets.normalize_value(:public_image, :origin) == :origin
      assert RemoteMediaPresets.normalize_value(:public_image, "local_cache") == :local_cache
      assert RemoteMediaPresets.normalize_value(:public_image, :fasp_cache) == :fasp_cache
    end

    test "drops anything else" do
      assert is_nil(RemoteMediaPresets.normalize_value(:public_image, "nope"))
      assert is_nil(RemoteMediaPresets.normalize_value(:public_image, nil))
      assert is_nil(RemoteMediaPresets.normalize_value(:public_image, 3))
    end

    test "a fallback knob takes :local_cache or :origin, as an atom or a string, and nothing else" do
      assert RemoteMediaPresets.normalize_value(:fallback_image, :local_cache) == :local_cache
      assert RemoteMediaPresets.normalize_value(:fallback_image, "origin") == :origin
      assert is_nil(RemoteMediaPresets.normalize_value(:fallback_image, :fasp_cache))
      assert is_nil(RemoteMediaPresets.normalize_value(:fallback_image, "nope"))
      assert is_nil(RemoteMediaPresets.normalize_value(:fallback_image, 3))
    end

    test "a max size knob takes a number of bytes above 0, or none, as a number or a string, and nothing else" do
      assert RemoteMediaPresets.normalize_value(:max_size_image, 3) == 3
      assert RemoteMediaPresets.normalize_value(:max_size_image, "3") == 3
      assert RemoteMediaPresets.normalize_value(:max_size_image, :none) == :none
      assert RemoteMediaPresets.normalize_value(:max_size_image, "none") == :none
      assert is_nil(RemoteMediaPresets.normalize_value(:max_size_image, 0))
      assert is_nil(RemoteMediaPresets.normalize_value(:max_size_image, -1))
      assert is_nil(RemoteMediaPresets.normalize_value(:max_size_image, 1.5))
      assert is_nil(RemoteMediaPresets.normalize_value(:max_size_image, "abc"))
    end
  end

  describe "presets" do
    defp effective(preset) do
      Config.put([RemoteMediaPresets, :preset], preset)
      RemoteMediaPresets.effective()
    end

    test ":default is the baseline" do
      assert effective(:default) == RemoteMediaPresets.baseline()
    end

    test ":origin loads everything from where it was posted" do
      assert effective(:origin) |> scope_kind_knobs() |> Map.values() |> Enum.uniq() == [:origin]
    end

    test "no preset changes the fallback and max size knobs" do
      for preset <- [:default, :origin, :private, :all] do
        effective = effective(preset)

        for kind <- @kinds do
          assert effective[knob(:fallback, kind)] == :local_cache
          assert effective[knob(:max_size, kind)] == :none
        end
      end
    end

    test ":private keeps private media here and loads public media from its origin, FASP or not" do
      Repatch.patch(RemoteMediaPresets, :fasp_supports?, [mode: :local], fn _, _ -> true end)
      effective = effective(:private)

      for kind <- @kinds do
        assert effective[knob(:direct, kind)] == :local_cache
        assert effective[knob(:non_public, kind)] == :local_cache
        assert effective[knob(:public, kind)] == :origin
      end
    end

    test ":all keeps a copy of everything" do
      assert effective(:all) |> scope_kind_knobs() |> Map.values() |> Enum.uniq() == [
               :local_cache
             ]
    end

    test ":custom is the stored values only" do
      Config.put([RemoteMediaPresets, :values], %{public_image: :local_cache})
      effective = effective(:custom)
      assert effective == %{public_image: :local_cache}
    end

    test "a stored value wins over the preset; an unknown knob and an unknown preset are dropped" do
      Config.put([RemoteMediaPresets, :values], %{public_image: :local_cache, nonsense: :origin})
      effective = effective(:origin)
      assert effective.public_image == :local_cache
      assert effective.public_video == :origin
      refute Map.has_key?(effective, :nonsense)

      assert effective(:made_up) == RemoteMediaPresets.effective()
      assert RemoteMediaPresets.current_preset() == :default
    end

    test "the presets are in config, in order" do
      assert Config.get([RemoteMediaPresets, :preset_names]) == [
               :default,
               :origin,
               :private,
               :all,
               :custom
             ]
    end
  end

  describe "declared settings" do
    alias Bonfire.Common.ConfigSettingsRegistry
    alias Bonfire.Common.Settings

    test "the preset and the stored values are declared, so the settings page lists them" do
      assert [_ | _] =
               preset =
               ConfigSettingsRegistry.declaration([:bonfire_files, RemoteMediaPresets, :preset])

      assert preset[:type] == {:enum, ~w(default origin private all custom)}
      assert preset[:scopes] == [:instance]
      assert is_binary(preset[:name])

      # each choice of the dropdown has its own text, not the stored value
      labels = preset[:labels]
      assert is_map(labels)
      assert Map.keys(labels) |> Enum.sort() == ~w(all custom default origin private)

      for {value, label} <- labels do
        assert is_binary(label) and label != "" and label != value
      end

      assert [_ | _] =
               values =
               ConfigSettingsRegistry.declaration([:bonfire_files, RemoteMediaPresets, :values])

      assert values[:type] == :map
      assert values[:scopes] == [:instance]
    end

    test "a preset outside the enum is refused, one of them is stored" do
      assert {:error, _} =
               Settings.put([RemoteMediaPresets, :preset], "nonsense",
                 scope: :instance,
                 skip_boundary_check: true
               )

      assert {:ok, _} =
               Settings.put([RemoteMediaPresets, :preset], "custom",
                 scope: :instance,
                 skip_boundary_check: true
               )

      assert {:ok, _} =
               Settings.put([RemoteMediaPresets, :preset], "origin",
                 scope: :instance,
                 skip_boundary_check: true
               )

      assert RemoteMediaPresets.current_preset() == :origin
    end
  end

  describe "kind/1" do
    test "is the top-level type of the media type, or document for the other types a definition takes" do
      assert RemoteMediaPresets.kind(row("image/png")) == :image
      assert RemoteMediaPresets.kind(row("video/mp4")) == :video
      assert RemoteMediaPresets.kind(row("audio/ogg")) == :audio
      assert RemoteMediaPresets.kind(row("application/pdf")) == :document
    end

    test "is nil for a link preview and for no type" do
      assert is_nil(RemoteMediaPresets.kind(row("link")))
      assert is_nil(RemoteMediaPresets.kind(row("video/embed")))
      assert is_nil(RemoteMediaPresets.kind(row("audio/embed")))
      assert is_nil(RemoteMediaPresets.kind(row(nil)))
    end
  end

  describe "decision/2" do
    test "answers from the knob of the row's scope and kind" do
      assert RemoteMediaPresets.decision(:direct, row("image/png")) == :local_cache
      assert RemoteMediaPresets.decision(:non_public, row("audio/ogg")) == :local_cache
      assert RemoteMediaPresets.decision(:public, row("image/png")) == :origin
    end

    test "follows the preset, and the stored value of one knob" do
      Config.put([RemoteMediaPresets, :preset], :all)
      assert RemoteMediaPresets.decision(:public, row("video/mp4")) == :local_cache

      Config.put([RemoteMediaPresets, :values], %{public_video: :fasp_cache})
      Repatch.patch(Bonfire.Files.Fasp, :provider_for, [mode: :local], fn _ -> %{} end)
      assert RemoteMediaPresets.decision(:public, row("video/mp4")) == :fasp_cache
    end

    test "a link preview, an unknown scope or no scope is loaded from the origin whatever the knobs" do
      Config.put([RemoteMediaPresets, :preset], :all)
      assert RemoteMediaPresets.decision(:direct, row("link")) == :origin
      assert RemoteMediaPresets.decision(:elsewhere, row("image/png")) == :origin
      assert RemoteMediaPresets.decision(nil, row("image/png")) == :origin
    end
  end

  describe "a FASP that stores media (decision/2 and the public baseline)" do
    @describetag :fasp
    @rms %{"id" => "rms", "version" => "0.1"}

    setup do
      # the database rolls back between tests, the cache does not
      Bonfire.Common.Cache.remove_group(:lists)
      test = self()

      Repatch.patch(Fasp.Media.Client, :features, [mode: :local], fn peer ->
        send(test, {:features, peer.local_id})

        case Process.get({:content_types, peer.local_id}) do
          nil ->
            {:ok, %{content_security_policy_hosts: [], content_types: [], representations: []}}

          types ->
            {:ok, %{content_security_policy_hosts: [], content_types: types, representations: []}}
        end
      end)

      :ok
    end

    defp fasp!(content_types) do
      {:ok, peer} =
        Bonfire.Fasp.Adapter.insert_peer(
          struct(Fasp.Peer, %{
            role: :client,
            # one host for each FASP: a server is one row
            base_url: "https://fasp#{System.unique_integer([:positive])}.example.com/fasp",
            local_id: "replaced by the id of the AP Peer",
            remote_id: "our-id-at-the-fasp",
            private_key: Fasp.Keys.generate(),
            remote_public_key: {:ed_pub, :ed25519, elem(Fasp.Keys.generate(), 2)},
            capabilities: [@rms],
            state: :registered
          })
        )

      Process.put({:content_types, peer.local_id}, content_types)
      peer
    end

    test "a provider listing image/png: a public PNG is stored by it, a WebP (same kind, not listed) is kept here, an MP4 as without a provider" do
      fasp!(["image/png"])

      assert RemoteMediaPresets.decision(:public, row("image/png")) == :fasp_cache
      assert RemoteMediaPresets.decision(:public, row("image/webp")) == :local_cache
      assert RemoteMediaPresets.decision(:public, row("video/mp4")) == :origin
    end

    test "a provider listing no types is picked for any public kind" do
      fasp!(nil)

      for type <- ["image/png", "video/mp4", "audio/ogg", "application/pdf"] do
        assert RemoteMediaPresets.decision(:public, row(type)) == :fasp_cache
      end
    end

    test "no provider: public media is loaded from its origin, as before" do
      assert RemoteMediaPresets.decision(:public, row("image/png")) == :origin
      assert RemoteMediaPresets.decision(:public, row("video/mp4")) == :origin
      refute_received {:features, _}
    end

    test "private media is kept here whatever the provider says" do
      fasp!(["image/png"])

      assert RemoteMediaPresets.decision(:direct, row("image/png")) == :local_cache
      assert RemoteMediaPresets.decision(:non_public, row("video/mp4")) == :local_cache
    end

    defp fasp_cache_in_every_scope!() do
      fasp!(["image/png"])

      Config.put([RemoteMediaPresets, :values], %{
        public_image: :fasp_cache,
        non_public_image: :fasp_cache,
        direct_image: :fasp_cache
      })
    end

    test "every scope's knob at :fasp_cache: a public PNG goes to the provider" do
      fasp_cache_in_every_scope!()

      assert RemoteMediaPresets.decision(:public, row("image/png")) == :fasp_cache
    end

    test "every scope's knob at :fasp_cache: a non-public PNG is kept here, not sent to the provider" do
      fasp_cache_in_every_scope!()

      assert RemoteMediaPresets.decision(:non_public, row("image/png")) == :local_cache
    end

    test "every scope's knob at :fasp_cache: a direct PNG is kept here, not sent to the provider" do
      fasp_cache_in_every_scope!()

      assert RemoteMediaPresets.decision(:direct, row("image/png")) == :local_cache
    end

    test "no provider takes the type: the fallback knob says where it is kept, here by default" do
      fasp!(["image/webp"])
      Config.put([RemoteMediaPresets, :values], %{public_image: :fasp_cache})

      assert RemoteMediaPresets.decision(:public, row("image/png")) == :local_cache

      Config.put([RemoteMediaPresets, :values], %{
        public_image: :fasp_cache,
        fallback_image: :origin
      })

      assert RemoteMediaPresets.decision(:public, row("image/png")) == :origin

      Config.put([RemoteMediaPresets, :values], %{
        public_image: :fasp_cache,
        fallback_image: :local_cache
      })

      assert RemoteMediaPresets.decision(:public, row("image/png")) == :local_cache
    end

    test "the fallback knob is not used when a provider takes the type, nor for another kind" do
      fasp!(["image/png"])

      Config.put([RemoteMediaPresets, :values], %{
        public_image: :fasp_cache,
        public_video: :fasp_cache,
        fallback_image: :origin
      })

      assert RemoteMediaPresets.decision(:public, row("image/png")) == :fasp_cache
      # no provider lists video/mp4, and the fallback of video is its own
      assert RemoteMediaPresets.decision(:public, row("video/mp4")) == :local_cache
    end

    test "a media with a declared size above the max size of its kind is loaded from its origin, though a provider takes its type" do
      fasp!(["image/png"])

      Config.put([RemoteMediaPresets, :values], %{public_image: :fasp_cache, max_size_image: 3})
      assert RemoteMediaPresets.decision(:public, row("image/png", 4_000_000)) == :origin

      Config.put([RemoteMediaPresets, :values], %{direct_image: :local_cache, max_size_image: 3})
      assert RemoteMediaPresets.decision(:direct, row("image/png", 4_000_000)) == :origin

      # the limit is per kind
      assert RemoteMediaPresets.decision(:direct, row("video/mp4", 4_000_000)) == :local_cache
    end

    test "the max size of a kind is in megabytes: 3 refuses a declared 4_000_000 bytes and takes 2_000_000" do
      Config.put([RemoteMediaPresets, :values], %{direct_image: :local_cache, max_size_image: 3})

      assert RemoteMediaPresets.decision(:direct, row("image/png", 4_000_000)) == :origin
      assert RemoteMediaPresets.decision(:direct, row("image/png", 2_000_000)) == :local_cache
    end

    test "a media at or under the max size, with no limit, with no declared size or an unusable one keeps the knob's result" do
      fasp!(["image/png"])

      Config.put([RemoteMediaPresets, :values], %{public_image: :fasp_cache, max_size_image: 3})
      assert RemoteMediaPresets.decision(:public, row("image/png", 3_000_000)) == :fasp_cache
      assert RemoteMediaPresets.decision(:public, row("image/png", 10)) == :fasp_cache
      assert RemoteMediaPresets.decision(:public, row("image/png")) == :fasp_cache
      assert RemoteMediaPresets.decision(:public, row("image/png", "big")) == :fasp_cache
      assert RemoteMediaPresets.decision(:public, row("image/png", nil)) == :fasp_cache

      Config.put([RemoteMediaPresets, :values], %{
        public_image: :fasp_cache,
        max_size_image: :none
      })

      assert RemoteMediaPresets.decision(:public, row("image/png", 5_000_000)) == :fasp_cache
    end

    test "a knob at :origin stays :origin whatever the size" do
      Config.put([RemoteMediaPresets, :values], %{public_image: :origin, max_size_image: 3})

      assert RemoteMediaPresets.decision(:public, row("image/png", 10)) == :origin
      assert RemoteMediaPresets.decision(:public, row("image/png", 5_000_000)) == :origin
    end

    test "the private preset never asks the provider" do
      fasp!(["image/png"])
      Config.put([RemoteMediaPresets, :preset], :private)

      assert RemoteMediaPresets.decision(:public, row("image/png")) == :origin
      assert RemoteMediaPresets.decision(:direct, row("image/png")) == :local_cache
      refute_received {:features, _}
    end

    test "a stored :fasp_cache for a kind with no provider that takes the type is kept here" do
      fasp!(["image/png"])
      Config.put([RemoteMediaPresets, :values], %{public_video: :fasp_cache})

      assert RemoteMediaPresets.decision(:public, row("video/mp4")) == :local_cache
    end
  end

  describe "scope/2" do
    test "a Message is direct, boundary or not" do
      assert RemoteMediaPresets.scope(nil, Bonfire.Data.Social.Message) == :direct

      assert RemoteMediaPresets.scope(:skip_boundary_check, Bonfire.Data.Social.Message) ==
               :direct
    end

    test "a boundary whose preset is the public one is public, another preset is non-public" do
      public_acl_id =
        Bonfire.Boundaries.Acls.preset_acl_ids("public", Config.get!(:preset_acls_match))
        |> List.first()

      public = %{
        object_id: "x",
        verbs: [:read],
        preset: %Bonfire.Data.AccessControl.Acl{id: public_acl_id}
      }

      mentions = %{
        object_id: "x",
        verbs: [:read],
        preset: %Bonfire.Data.AccessControl.Acl{id: Needle.UID.generate()}
      }

      assert RemoteMediaPresets.scope(public, Bonfire.Data.Social.Post) == :public
      assert RemoteMediaPresets.scope(mentions, Bonfire.Data.Social.Post) == :non_public
    end

    test "no boundary, none loaded, or none with a preset is public (loaded from the origin as before)" do
      assert RemoteMediaPresets.scope(nil, Bonfire.Data.Social.Post) == :public
      assert RemoteMediaPresets.scope(:skip_boundary_preload, Bonfire.Data.Social.Post) == :public

      assert RemoteMediaPresets.scope(
               %{object_id: "x", verbs: [], preset: nil},
               Bonfire.Data.Social.Post
             ) == :public
    end
  end
end
