# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.GraphQLChannel do
  @moduledoc """
  The channel of GraphQL documents. It hands them to `Absinthe.Phoenix.Channel` under the limits of `/api/v1/graphql`.
  """
  use Phoenix.Channel

  use Utils.CompileTimeEnvHelper,
    graphql_max_complexity: [:block_scout_web, [Api.GraphQL, :max_complexity]],
    graphql_token_limit: [:block_scout_web, [Api.GraphQL, :token_limit]]

  alias Absinthe.Phoenix.Channel, as: AbsintheChannel
  alias BlockScoutWeb.RateLimit

  @limits [analyze_complexity: true, max_complexity: @graphql_max_complexity, token_limit: @graphql_token_limit]

  @impl true
  def join(topic, params, socket) do
    {:ok, socket} = AbsintheChannel.join(topic, params, socket)
    {:ok, update_in(socket.assigns.absinthe.opts, &Keyword.merge(&1, @limits))}
  end

  @impl true
  def handle_in("doc", payload, socket) do
    case RateLimit.check_rate_limit_graphql(socket.assigns.rate_limit_conn, 1) do
      {:deny, _time_to_reset, _limit, _period} ->
        {:reply, {:error, %{errors: [%{message: "Too many requests"}]}}, socket}

      _ ->
        # Absinthe replaces the options of the socket after each document. The limits would be gone, and after a refused
        # document also the context that subscriptions need, so the socket keeps the options from `join/3`.
        {:reply, reply, _socket} = AbsintheChannel.handle_in("doc", payload, socket)
        {:reply, reply, socket}
    end
  end

  def handle_in(event, payload, socket), do: AbsintheChannel.handle_in(event, payload, socket)

  @impl true
  defdelegate handle_info(message, socket), to: AbsintheChannel
end
