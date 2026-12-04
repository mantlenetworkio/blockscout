# SPDX-License-Identifier: LicenseRef-Blockscout
defmodule Utils.HttpClient.HTTPoisonHelperTest do
  use ExUnit.Case, async: true

  alias Utils.HttpClient.HTTPoisonHelper

  describe "request_opts/1" do
    test "forwards max_body_length to HTTPoison" do
      opts = HTTPoisonHelper.request_opts(max_body_length: 1024, pool: :some_pool)

      assert opts[:max_body_length] == 1024
      assert Keyword.fetch!(opts[:hackney], :pool) == :some_pool
    end

    test "sets no body cap when max_body_length is absent" do
      opts = HTTPoisonHelper.request_opts(recv_timeout: 1_000)

      refute Keyword.has_key?(opts, :max_body_length)
      assert opts[:recv_timeout] == 1_000
    end

    test "verifies the certificate of a pinned request against the hostname, which it also sends as SNI" do
      opts = HTTPoisonHelper.request_opts(hostname: "example.com", timeout: 1_000)

      assert [server_name_indication: ~c"example.com", verify_fun: {verify_fun, [check_hostname: ~c"example.com"]}] =
               opts[:ssl]

      assert verify_fun == (&:ssl_verify_hostname.verify_fun/3)
      assert opts[:timeout] == 1_000
    end

    test "trims the trailing dot of the hostname" do
      opts = HTTPoisonHelper.request_opts(hostname: "example.com.")

      assert Keyword.fetch!(opts[:ssl], :server_name_indication) == ~c"example.com"
      assert {_verify_fun, [check_hostname: ~c"example.com"]} = Keyword.fetch!(opts[:ssl], :verify_fun)
    end

    # hackney merges its defaults for the URL host, i.e. the IP literal, under these options; SNI
    # alone would leave its certificate check on the IP and fail every pinned HTTPS request.
    test "verifies a pinned TLS connection against the hostname, not the IP literal" do
      {port, cacerts} = start_tls_server("pinned.example")
      url = "https://127.0.0.1:#{port}/meta"

      with_ca = fn host ->
        HTTPoisonHelper.request_opts(hostname: host, timeout: 5_000)
        |> Keyword.update!(:ssl, &(&1 ++ [cacerts: cacerts]))
      end

      assert {:ok, %HTTPoison.Response{status_code: 200, body: "ok"}} =
               HTTPoison.get(url, [{"Host", "pinned.example"}], with_ca.("pinned.example"))

      assert {:error, %HTTPoison.Error{reason: {:tls_alert, {:handshake_failure, other_host_error}}}} =
               HTTPoison.get(url, [{"Host", "other.example"}], with_ca.("other.example"))

      assert to_string(other_host_error) =~ "hostname_check_failed"
    end

    test "leaves an insecure request with a hostname to hackney's insecure flag" do
      # Any `:ssl` option makes hackney ignore `:insecure` and verify the peer.
      opts = HTTPoisonHelper.request_opts(hostname: "example.com", insecure: true)

      refute Keyword.has_key?(opts, :ssl)
      assert :insecure in opts[:hackney]
    end
  end

  # A TLS server on 127.0.0.1 with a certificate for `hostname` signed by a fresh CA; answers
  # every request with 200 "ok". Returns the port and the CA certificates to trust.
  defp start_tls_server(hostname) do
    rsa = {:rsa, 2048, 65_537}
    san = {:Extension, {2, 5, 29, 17}, false, [{:dNSName, to_charlist(hostname)}]}

    data =
      :public_key.pkix_test_data(%{
        server_chain: %{root: [key: rsa], peer: [key: rsa, extensions: [san]]},
        client_chain: %{root: [key: rsa], peer: [key: rsa]}
      })

    server_opts =
      Keyword.merge(data.server_config,
        verify: :verify_none,
        fail_if_no_peer_cert: false,
        ip: {127, 0, 0, 1},
        active: false,
        reuseaddr: true
      )

    {:ok, listen} = :ssl.listen(0, server_opts)
    {:ok, {_ip, port}} = :ssl.sockname(listen)
    acceptor = spawn(fn -> serve_tls(listen) end)

    on_exit(fn ->
      Process.exit(acceptor, :kill)
      :ssl.close(listen)
    end)

    {port, Keyword.fetch!(data.client_config, :cacerts)}
  end

  defp serve_tls(listen) do
    case :ssl.transport_accept(listen) do
      {:ok, socket} ->
        with {:ok, socket} <- :ssl.handshake(socket, 5_000) do
          _ = :ssl.recv(socket, 0, 5_000)
          :ssl.send(socket, "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok")
          :ssl.close(socket)
        end

        serve_tls(listen)

      {:error, _reason} ->
        :ok
    end
  end
end
