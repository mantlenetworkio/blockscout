defmodule Explorer.QueryPlanHelper do
  @moduledoc """
  Checks in tests that a hot query can be served by the intended index.
  """

  alias Explorer.Repo

  @doc """
  Runs `fun`, takes the first query it sends that reads `table`, and returns that query's `EXPLAIN` output. The table
  is analyzed first and sequential scans are disabled, so the plan shows the index Postgres would pick on a real
  table. On a near-empty table every index costs the same, so give it some unrelated rows first.
  """
  @spec plan(String.t(), (-> any())) :: String.t()
  def plan(table, fun), do: table |> plans(fun) |> hd()

  @doc """
  Same as `plan/2`, for every query `fun` sends that reads `table`, in the order they are sent.
  """
  @spec plans(String.t(), (-> any())) :: [String.t()]
  def plans(table, fun) do
    handler_id = {__MODULE__, make_ref()}
    test_process = self()
    quoted_table = ~s("#{table}")

    :ok =
      :telemetry.attach(
        handler_id,
        [:explorer, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if self() == test_process and String.contains?(metadata.query, quoted_table) do
            send(test_process, {handler_id, metadata.query, metadata.params})
          end
        end,
        nil
      )

    try do
      fun.()
    after
      :telemetry.detach(handler_id)
    end

    case received_queries(handler_id) do
      [] ->
        raise "the function sent no query on #{table}"

      queries ->
        Repo.query!("ANALYZE #{table}")
        Repo.query!("SET LOCAL enable_seqscan = off")

        Enum.map(queries, fn {query, params} ->
          %{rows: rows} = Repo.query!("EXPLAIN " <> query, params)
          Enum.map_join(rows, "\n", &hd/1)
        end)
    end
  end

  defp received_queries(handler_id) do
    receive do
      {^handler_id, query, params} -> [{query, params} | received_queries(handler_id)]
    after
      0 -> []
    end
  end
end
