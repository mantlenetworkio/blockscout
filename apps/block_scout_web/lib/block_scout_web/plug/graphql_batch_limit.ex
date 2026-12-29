# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.Plug.GraphQLBatchLimit do
  @moduledoc """
  Refuses a GraphQL request with more than one query.

  `Absinthe.Plug` takes a batch from the parsed `_json` and `operations` params. `Plug.Parsers` puts a JSON array into
  `_json`, but a JSON object and the query string can name both params too, and `Absinthe.Plug` decodes them if they
  are strings.
  """
  alias Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    if batch?(conn.params["_json"]) or batch?(conn.params["operations"]), do: refuse(conn), else: conn
  end

  defp batch?(queries) when is_list(queries), do: length(queries) > 1
  defp batch?(json) when is_binary(json), do: match?({:ok, [_, _ | _]}, Jason.decode(json))
  defp batch?(_), do: false

  defp refuse(conn) do
    conn
    |> Conn.put_resp_content_type("application/json")
    |> Conn.send_resp(400, Jason.encode!(%{errors: [%{message: "Max batch size is 1"}]}))
    |> Conn.halt()
  end
end
