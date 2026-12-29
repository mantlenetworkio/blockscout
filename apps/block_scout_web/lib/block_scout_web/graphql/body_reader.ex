# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule BlockScoutWeb.GraphQL.BodyReader do
  @moduledoc """
  This module is responsible for reading the body of a graphql request, limiting its size and counting the number of
  queries in the body.

  It is plugged in before `Plug.Parsers` and reads the body whatever the request declares. The `:length` option of
  `Plug.Parsers` does not bound every request: the Cowboy adapter returns a longer body if it ends within the read that
  crosses the limit, and `Absinthe.Plug` reads the body itself, with a limit of 8 MB, when no parser has done so
  (a request without a content type, or a GET request).
  """

  @behaviour Plug

  alias Plug.{BadRequestError, Conn, TimeoutError}
  alias Plug.Parsers.RequestTooLargeError

  @max_number_of_queries 1
  @max_body_length 100_000

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    {body, conn} = read_limited_body(conn)
    conn = Conn.assign(conn, :raw_body, body)

    if body != "" and document?(conn) do
      %{conn | body_params: %{"query" => body}}
    else
      conn
    end
  end

  @doc """
  The body reader of the JSON parser: returns the body that `call/2` has read.
  """
  def read_body(%Conn{assigns: %{raw_body: body}} = conn, _opts) do
    json_body = Jason.decode!(body)

    json_body_length =
      if is_list(json_body) do
        Enum.count(json_body)
      else
        1
      end

    error = %{errors: [%{message: "Max batch size is 1"}]}

    if json_body_length > @max_number_of_queries do
      {:ok, "",
       conn
       |> Conn.put_resp_content_type("application/json")
       |> Conn.resp(400, Jason.encode!(error))
       |> Conn.halt()}
    else
      {:ok, body, conn}
    end
  end

  defp read_limited_body(conn) do
    case Conn.read_body(conn, length: @max_body_length, read_length: @max_body_length) do
      {:ok, body, conn} when byte_size(body) <= @max_body_length -> {body, conn}
      {:error, :timeout} -> raise TimeoutError
      {:error, _} -> raise BadRequestError
      _ -> raise RequestTooLargeError
    end
  end

  # the body is the document itself, not a JSON object with the document in it
  defp document?(conn) do
    case Conn.get_req_header(conn, "content-type") do
      [] -> true
      [content_type | _] -> match?({:ok, "application", "graphql", _}, Conn.Utils.content_type(content_type))
    end
  end
end
