# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.MediaOptionalExtensionsTest do
  @moduledoc """
  `Bonfire.Files.Media` doesn't depend on the extensions it only uses when they are there: without `Bonfire.Me.Accounts` nobody counts as an admin, and without the federation extension a link is fetched as a plain web page.

  A disabled module is still compiled in the test app, so a direct call to it would still work: the tests see whether the call was made (the federation one, with `Repatch`) or what it answered (the admin check).
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend
  import Tesla.Mock

  import Bonfire.UI.Common.Testing.Helpers, only: [fake_admin!: 1]

  alias Bonfire.Files.Media

  @adapter_utils Bonfire.Federate.ActivityPub.AdapterUtils

  describe "may_modify?/3 without Bonfire.Me.Accounts" do
    setup do
      owner = fake_user!()
      admin = fake_admin!(fake_account!())

      media =
        Media.maybe_save(
          owner,
          "https://example.com/optional-ext/#{System.unique_integer([:positive])}",
          %{}
        )

      {:ok, owner: owner, admin: admin, media: media}
    end

    test "control: an admin who isn't the creator may modify it while Accounts is enabled", ctx do
      assert Media.may_modify?(ctx.admin, ctx.media)
    end

    test "the creator may modify it, with or without Accounts", ctx do
      assert Media.may_modify?(ctx.owner, ctx.media)

      Process.put([:bonfire_me, Bonfire.Me.Accounts, :modularity], :disabled)

      assert Media.may_modify?(ctx.owner, ctx.media)
    end

    test "someone else isn't an admin when Accounts is disabled, and gets false", ctx do
      Process.put([:bonfire_me, Bonfire.Me.Accounts, :modularity], :disabled)

      assert Media.may_modify?(ctx.admin, ctx.media) == false
    end
  end

  describe "ap_aware_fetch/2 without the federation extension" do
    @url "https://example.com/optional-ext-page"
    @page "<html><head><title>Plain page</title></head><body>plain</body></html>"

    setup do
      mock_global(fn
        %{method: :get, url: @url} = env ->
          %Tesla.Env{env | status: 200, headers: [{"content-type", "text/html"}], body: @page}

        _ ->
          %Tesla.Env{status: 404, body: ""}
      end)

      :ok
    end

    test "control: with federation enabled the federation fetch is made, and its refusal stands" do
      test_pid = self()

      Repatch.patch(@adapter_utils, :get_or_fetch_and_create_by_uri, [mode: :shared], fn url,
                                                                                         _opts ->
        send(test_pid, {:ap_fetch, url})
        Process.get(:refusal)
      end)

      for refusal <- [{:error, :not_allowed}, {:error, {:ssrf, :private_address}}] do
        Process.put(:refusal, refusal)

        assert ^refusal = Media.ap_aware_fetch(@url)
        assert_received {:ap_fetch, @url}
      end
    end

    test "with it disabled the federation fetch isn't made and the page is fetched plainly" do
      test_pid = self()

      Repatch.patch(@adapter_utils, :get_or_fetch_and_create_by_uri, [mode: :shared], fn url,
                                                                                         _opts ->
        send(test_pid, {:ap_fetch, url})
        {:error, :not_allowed}
      end)

      Process.put([:bonfire_federate_activitypub, :modularity], :disabled)

      assert {:ok, body, 200, _content_type} = Media.ap_aware_fetch(@url)
      assert body =~ "Plain page"
      refute_received {:ap_fetch, _}
    end
  end
end
