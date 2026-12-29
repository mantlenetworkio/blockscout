# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.GraphQL.RequestSizeLimitTest do
  # The requests go to the running server: the adapter of Plug.Test applies the length limit of a body in another way
  # than Cowboy does.
  use BlockScoutWeb.ConnCase

  alias Mint.HTTP

  @limit 100_000
  @json {"content-type", "application/json"}
  @graphql {"content-type", "application/graphql"}

  defmodule SocketClient do
    use WebSockex

    def start(url, test), do: WebSockex.start(url, __MODULE__, test)

    @impl true
    def handle_frame({:text, message}, test) do
      send(test, {:message, Jason.decode!(message)})
      {:ok, test}
    end

    @impl true
    def handle_disconnect(%{reason: reason}, test) do
      send(test, {:disconnected, reason})
      {:ok, test}
    end
  end

  describe "HTTP" do
    for {name, method, headers, encoding} <- [
          {"a JSON body", "POST", [@json], :json},
          {"a GraphQL body", "POST", [@graphql], :document},
          {"a body without a content type", "POST", [], :document},
          {"the body of a GET request", "GET", [], :document}
        ],
        transfer <- [:content_length, :chunked] do
      @tag method: method, headers: headers, encoding: encoding, transfer: transfer
      test "limits #{name} (#{transfer})", context do
        for path <- ["/api/v1/graphql", "/graphiql"] do
          assert {200, response} = request(path, body(context.encoding, @limit), context)
          assert Jason.decode!(response) == %{"data" => %{"__typename" => "RootQueryType"}}

          assert {413, ~s("Request body too large")} = request(path, body(context.encoding, @limit + 1), context)
          assert {413, _} = request(path, body(context.encoding, 3 * @limit), context)
        end
      end
    end

    test "still refuses a batch of queries" do
      context = %{method: "POST", headers: [@json], transfer: :content_length}
      batch = Jason.encode!([%{"query" => "{__typename}"}, %{"query" => "{__typename}"}])

      assert {400, response} = request("/api/v1/graphql", batch, context)
      assert Jason.decode!(response) == %{"errors" => [%{"message" => "Max batch size is 1"}]}
    end
  end

  describe "WebSocket" do
    setup do
      {:ok, client} = SocketClient.start("ws://localhost:#{port()}/socket/websocket?vsn=2.0.0", self())
      on_exit(fn -> Process.exit(client, :kill) end)

      send_event(client, "phx_join", %{})
      assert_receive {:message, [_, _, _, "phx_reply", %{"status" => "ok"}]}, 5_000

      {:ok, client: client}
    end

    test "answers a document within the limit", %{client: client} do
      send_event(client, "doc", %{"query" => body(:document, @limit - 1_000)})

      assert_receive {:message, [_, _, _, "phx_reply", %{"response" => %{"data" => %{"__typename" => _}}}]}, 5_000
    end

    test "closes the connection on a larger message", %{client: client} do
      send_event(client, "doc", %{"query" => body(:document, @limit)})

      # 1009: message too big
      assert_receive {:disconnected, {:remote, 1009, _}}, 5_000
    end
  end

  defp port, do: BlockScoutWeb.Endpoint.config(:http)[:port]

  defp body(:json, size), do: String.pad_trailing(~s({"query":"{__typename}"}), size)
  defp body(:document, size), do: String.pad_trailing("{__typename}", size)

  defp request(path, body, %{method: method, headers: headers, transfer: transfer}) do
    {:ok, conn} = HTTP.connect(:http, "localhost", port())
    headers = [{"accept", "application/json"} | headers]

    {:ok, conn, ref} =
      case transfer do
        :content_length ->
          HTTP.request(conn, method, path, headers, body)

        :chunked ->
          {:ok, conn, ref} = HTTP.request(conn, method, path, headers, :stream)
          {:ok, conn} = HTTP.stream_request_body(conn, ref, body)
          {:ok, conn} = HTTP.stream_request_body(conn, ref, :eof)
          {:ok, conn, ref}
      end

    receive_response(conn, ref, nil, "")
  end

  defp receive_response(conn, ref, status, body) do
    {:ok, conn, responses} =
      receive do
        message -> HTTP.stream(conn, message)
      after
        5_000 -> flunk("no response")
      end

    status =
      Enum.find_value(responses, status, fn response -> match?({:status, ^ref, _}, response) && elem(response, 2) end)

    body = for {:data, ^ref, data} <- responses, into: body, do: data

    if {:done, ref} in responses do
      HTTP.close(conn)
      {status, body}
    else
      receive_response(conn, ref, status, body)
    end
  end

  defp send_event(client, event, payload) do
    WebSockex.send_frame(client, {:text, Jason.encode!(["1", "1", "__absinthe__:control", event, payload])})
  end
end
