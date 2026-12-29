# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.GraphQLChannelTest do
  use BlockScoutWeb.SubscriptionCase

  @query "{__typename}"

  setup do
    config = Application.get_env(:block_scout_web, Api.GraphQL)
    Application.put_env(:block_scout_web, Api.GraphQL, Keyword.put(config, :rate_limit_disabled?, true))
    on_exit(fn -> Application.put_env(:block_scout_web, Api.GraphQL, config) end)
  end

  test "refuses a document over the complexity limit, also after other documents", %{socket: socket} do
    query = """
    {
      transaction(hash: "0x69e3923eef50eada197c3336d546936d0c994211492c9f947a24c02827568f9f") {
        internal_transactions(first: 1000) { edges { cursor } }
      }
    }
    """

    for _ <- 1..2 do
      assert_reply(push_doc(socket, query), :error, %{errors: [%{message: message} | _]}, 5_000)
      assert message =~ "is too complex"

      assert_reply(push_doc(socket, @query), :ok, %{data: %{"__typename" => "RootQueryType"}}, 5_000)
    end
  end

  test "refuses a document over the token limit, also after other documents", %{socket: socket} do
    query = "{" <> String.duplicate("__typename ", 1_001) <> "}"

    for _ <- 1..2 do
      assert_reply(push_doc(socket, query), :error, %{errors: [%{message: "Token limit exceeded"}]}, 5_000)
      assert_reply(push_doc(socket, @query), :ok, %{data: %{"__typename" => "RootQueryType"}}, 5_000)
    end
  end

  test "answers documents whose connection has no usable number of nodes", %{socket: socket} do
    hash = to_string(insert(:token_transfer, transaction: insert(:transaction)).token_contract_address_hash)

    for {arguments, status} <- [
          {"first: null, last: 1, count: 1", :ok},
          {"count: 1", :ok},
          {"first: -1", :ok}
        ] do
      query = ~s|{ token_transfers(token_contract_address_hash: "#{hash}", #{arguments}) { edges { cursor } } }|
      assert_reply(push_doc(socket, query), ^status, %{data: _}, 5_000)
    end

    assert_reply(push_doc(socket, @query), :ok, %{data: %{"__typename" => "RootQueryType"}}, 5_000)
  end

  describe "rate limit" do
    setup do
      config = Application.get_env(:block_scout_web, Api.GraphQL)
      remote_ip = Application.get_env(:block_scout_web, :remote_ip)

      on_exit(fn ->
        Application.put_env(:block_scout_web, Api.GraphQL, config)
        Application.put_env(:block_scout_web, :remote_ip, remote_ip)
        :ets.delete_all_objects(BlockScoutWeb.RateLimit.Hammer.ETS)
      end)

      Application.put_env(
        :block_scout_web,
        Api.GraphQL,
        Keyword.merge(config,
          rate_limit_disabled?: false,
          limit_by_ip: 2,
          time_interval_limit_by_ip: :timer.hours(1),
          global_limit: 1_000,
          limit_by_key: 1_000,
          static_api_key: "graphql-channel-test-key"
        )
      )

      Application.put_env(:block_scout_web, :remote_ip, Keyword.put(remote_ip, :is_blockscout_behind_proxy, true))
    end

    test "counts the documents of a client over all its connections" do
      first = connect_from("203.0.113.1")
      assert_reply(push_doc(first, @query), :ok, %{data: _}, 5_000)
      assert_reply(push_doc(first, @query), :ok, %{data: _}, 5_000)
      assert_reply(push_doc(first, @query), :error, %{errors: [%{message: "Too many requests"}]}, 5_000)

      assert_reply(push_doc(connect_from("203.0.113.1"), @query), :error, %{errors: _}, 5_000)
      assert_reply(push_doc(connect_from("203.0.113.2"), @query), :ok, %{data: _}, 5_000)
    end

    test "ignores an API key that is not a string" do
      socket = connect_from("203.0.113.4", %{"apikey" => ["key"]})
      assert_reply(push_doc(socket, @query), :ok, %{data: _}, 5_000)
    end

    test "applies the limit of an API key" do
      for socket <- [
            connect_from("203.0.113.3", %{"apikey" => "graphql-channel-test-key"}),
            connect_from("203.0.113.3", %{}, [{"x-api-key", "graphql-channel-test-key"}])
          ],
          _ <- 1..3 do
        assert_reply(push_doc(socket, @query), :ok, %{data: _}, 5_000)
      end
    end
  end

  defp connect_from(ip, params \\ %{}, headers \\ []) do
    connect_info = %{peer_data: %{address: {10, 0, 0, 1}}, x_headers: [{"x-forwarded-for", ip} | headers]}
    {:ok, socket} = connect(BlockScoutWeb.UserSocket, params, connect_info)
    {:ok, socket} = join_absinthe(socket)
    socket
  end
end
