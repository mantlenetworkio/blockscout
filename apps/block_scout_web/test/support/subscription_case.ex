# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.SubscriptionCase do
  @moduledoc """
  This module defines the test case to be used by GraphQL subscription tests.
  """

  use ExUnit.CaseTemplate

  import Phoenix.ChannelTest, only: [connect: 3]

  @endpoint BlockScoutWeb.Endpoint

  using do
    quote do
      # Import conveniences for testing with channels
      use BlockScoutWeb.ChannelCase
      use Absinthe.Phoenix.SubscriptionTest, schema: BlockScoutWeb.GraphQL.Schema
    end
  end

  @dialyzer {:nowarn_function, __ex_unit_setup_0: 1}
  setup do
    {:ok, socket} =
      connect(BlockScoutWeb.UserSocket, %{}, %{peer_data: %{address: {127, 0, 0, 1}}, x_headers: []})

    {:ok, socket} = Absinthe.Phoenix.SubscriptionTest.join_absinthe(socket)

    {:ok, socket: socket}
  end
end
