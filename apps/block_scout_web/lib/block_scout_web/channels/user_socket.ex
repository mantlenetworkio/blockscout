# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.UserSocket do
  use Phoenix.Socket

  alias Plug.Conn

  # what `use Absinthe.Phoenix.Socket` declares, with a channel of our own that applies the limits of the GraphQL API
  channel("__absinthe__:*", BlockScoutWeb.GraphQLChannel,
    assigns: %{
      __absinthe_schema__: BlockScoutWeb.GraphQL.Schema,
      __absinthe_pipeline__: nil,
      __absinthe_gc_interval__: nil
    }
  )

  channel("addresses_old:*", BlockScoutWeb.AddressChannel)
  channel("blocks_old:*", BlockScoutWeb.BlockChannel)
  channel("exchange_rate_old:*", BlockScoutWeb.ExchangeRateChannel)
  channel("rewards_old:*", BlockScoutWeb.RewardChannel)
  channel("transactions_old:*", BlockScoutWeb.TransactionChannel)
  channel("tokens_old:*", BlockScoutWeb.TokenChannel)
  channel("token_instances_old:*", BlockScoutWeb.TokenInstanceChannel)

  def connect(params, socket, connect_info) do
    socket = assign(socket, :rate_limit_conn, rate_limit_conn(params, connect_info))

    case params do
      %{"locale" => locale} -> {:ok, assign(socket, :locale, locale)}
      _ -> {:ok, socket}
    end
  end

  def id(_socket), do: nil

  # The parts of the request that the rate limit of the GraphQL API looks at. Phoenix passes on only the headers that
  # start with "x-", so with another header in API_RATE_LIMIT_REMOTE_IP_HEADERS the clients share the limit of the proxy.
  defp rate_limit_conn(params, connect_info) do
    %Conn{
      remote_ip: connect_info.peer_data.address,
      req_headers: connect_info.x_headers,
      query_params: Map.take(params, ["apikey"])
    }
  end
end
