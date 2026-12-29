# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Plug.GraphQLBatchLimitTest do
  use BlockScoutWeb.ConnCase

  @query %{"query" => "{__typename}"}
  @batch [@query, @query]
  @refusal %{"errors" => [%{"message" => "Max batch size is 1"}]}

  setup do
    config = Application.get_env(:block_scout_web, Api.GraphQL)
    Application.put_env(:block_scout_web, Api.GraphQL, Keyword.put(config, :rate_limit_disabled?, true))
    on_exit(fn -> Application.put_env(:block_scout_web, Api.GraphQL, config) end)
  end

  for path <- ["/api/v1/graphql", "/graphiql"] do
    @tag path: path
    test "#{path} refuses more than one query, whichever param holds them", %{conn: conn, path: path} do
      encoded = Jason.encode!(@batch)

      for body <- [@batch, %{"_json" => @batch}, %{"_json" => encoded}, %{"operations" => encoded}] do
        assert conn |> post_json(path, body) |> json_response(400) == @refusal
      end

      for param <- ["_json", "operations"] do
        assert conn |> get(path, %{param => encoded}) |> json_response(400) == @refusal

        assert conn |> post_json(path <> "?" <> URI.encode_query(%{param => encoded}), %{}) |> json_response(400) ==
                 @refusal
      end
    end

    @tag path: path
    test "#{path} answers a single query", %{conn: conn, path: path} do
      data = %{"data" => %{"__typename" => "RootQueryType"}}

      assert conn |> post_json(path, @query) |> json_response(200) == data

      # a batch of one, in every form that a larger batch is refused in
      for body <- [[@query], %{"_json" => [@query]}, %{"_json" => Jason.encode!([@query])}] do
        assert conn |> post_json(path, body) |> json_response(200) == [%{"payload" => data}]
      end

      assert conn |> get(path, @query) |> json_response(200) == data
    end
  end

  test "answers 400 to a body that is not JSON or holds a very long number", %{conn: conn} do
    for body <- ["{", ~s({"query":"{__typename}","variables":{"n":#{String.duplicate("7", 90_000)}}})] do
      assert_error_sent(400, fn ->
        conn |> put_req_header("content-type", "application/json") |> post("/api/v1/graphql", body)
      end)
    end
  end

  defp post_json(conn, path, body) do
    conn |> put_req_header("content-type", "application/json") |> post(path, Jason.encode!(body))
  end
end
