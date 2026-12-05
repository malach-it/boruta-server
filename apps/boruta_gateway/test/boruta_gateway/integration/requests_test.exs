defmodule BorutaGateway.RequestsIntegrationTest do
  use ExUnit.Case, async: false
  use BorutaGateway.DataCase

  alias Boruta.AccessTokensAdapter
  alias Boruta.ClientsAdapter
  alias Boruta.Ecto.Admin
  alias Boruta.Ecto.ClientStore
  alias BorutaAuth.Plugs.RateLimit.Counter
  alias BorutaGateway.Certificate
  alias BorutaGateway.ConfigurationLoader
  alias BorutaGateway.HttpGateway
  alias BorutaGateway.HttpsGateway
  alias BorutaGateway.Repo
  alias BorutaGateway.RequestsIntegrationTest.HttpClient
  alias BorutaGateway.Upstreams
  alias BorutaGateway.Upstreams.Upstream
  alias Ecto.Adapters.SQL.Sandbox

  defmodule BasicResourceOwners do
    def get_by(username: "alice") do
      {:ok, %Boruta.Oauth.ResourceOwner{sub: "user-id", username: "alice"}}
    end

    def get_by(username: _username), do: {:error, "Invalid username or password."}

    def check_password(%Boruta.Oauth.ResourceOwner{username: "alice"}, "password"), do: :ok

    def check_password(_resource_owner, _password),
      do: {:error, "Invalid username or password."}

    def authorized_scopes(_resource_owner), do: []
  end

  setup_all do
    Finch.start_link(name: HttpClient)

    :ok
  end

  describe "requests" do
    setup do
      {:ok, %Boruta.Ecto.Client{id: client_id}} = Admin.create_client(%{})

      {:ok, access_token} =
        AccessTokensAdapter.create(
          %{
            client: ClientsAdapter.get_client(client_id),
            scope: "test"
          },
          []
        )

      {:ok, access_token: access_token}
    end

    test "returns a 404 when no upstream found" do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          Upstreams.create_upstream(%{
            scheme: "http",
            host: "should.not.be.called",
            port: 80,
            uris: ["/upstream"]
          })

          Process.sleep(100)

          request = Finch.build(:get, "http://localhost:7777/no_upstream", [], "")

          assert {:ok, %Finch.Response{body: body, status: 404}} =
                   Finch.request(request, HttpClient)

          assert body == "No upstream has been found corresponding to the given request."
        after
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "returns a 404 when no upstream persisted" do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          parent = self()
          handler_id = :gateway_real_ip_test

          :telemetry.attach(
            handler_id,
            [:boruta_gateway, :request, :stop],
            fn _event, _measurements, metadata, _config ->
              send(parent, {:gateway_request_log, metadata})
            end,
            :ok
          )

          request =
            Finch.build(
              :get,
              "http://localhost:7777/no_upstream",
              [{"x-real-ip", "203.0.113.1"}],
              ""
            )

          assert {:ok, %Finch.Response{body: body, status: 404}} =
                   Finch.request(request, HttpClient)

          assert body == "No upstream has been found corresponding to the given request."

          assert_receive {:gateway_request_log, %{remote_ip: "203.0.113.1"}}
        after
          :telemetry.detach(:gateway_real_ip_test)
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "returns a 400 for malformed request lines" do
      {:ok, socket} =
        :gen_tcp.connect(~c"localhost", 7777, [:binary, {:packet, :raw}, {:active, false}], 1_000)

      :ok = :gen_tcp.send(socket, "BAD\r\n\r\n")

      assert {:ok, response} = :gen_tcp.recv(socket, 0, 1_000)
      assert response =~ "HTTP/1.1 400 Bad Request"

      :gen_tcp.close(socket)
    end

    test "closes oversized upstream response buffers" do
      previous_max_response_buffer_bytes =
        Application.get_env(:boruta_gateway, :max_response_buffer_bytes)

      Application.put_env(:boruta_gateway, :max_response_buffer_bytes, 64)

      on_exit(fn ->
        case previous_max_response_buffer_bytes do
          nil ->
            Application.delete_env(:boruta_gateway, :max_response_buffer_bytes)

          value ->
            Application.put_env(:boruta_gateway, :max_response_buffer_bytes, value)
        end
      end)

      with_upstream_server(
        fn request ->
          assert request =~ "GET /large HTTP/1.1"

          response_body(String.duplicate("a", 100), status: "200 OK", content_type: "text/plain")
        end,
        fn port ->
          Sandbox.unboxed_run(Repo, fn ->
            try do
              Upstreams.create_upstream(%{
                scheme: "http",
                host: "127.0.0.1",
                port: port,
                uris: ["/large"],
                authorize: false
              })

              Process.sleep(100)

              request = Finch.build(:get, "http://localhost:7777/large", [], "")

              assert {:ok, %Finch.Response{status: 502}} = Finch.request(request, HttpClient)
            after
              Repo.delete_all(Upstream)
            end
          end)
        end
      )
    end

    test "generates request ids with secure random entropy when none is provided" do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          parent = self()
          handler_id = :gateway_request_id_test

          :telemetry.attach(
            handler_id,
            [:boruta_gateway, :request, :stop],
            fn _event, _measurements, metadata, _config ->
              send(parent, {:gateway_request_log, metadata})
            end,
            :ok
          )

          request = Finch.build(:get, "http://localhost:7777/no_upstream", [], "")

          assert {:ok, %Finch.Response{body: body, status: 404}} =
                   Finch.request(request, HttpClient)

          assert body == "No upstream has been found corresponding to the given request."

          assert_receive {:gateway_request_log, %{request_id: request_id}}
          assert request_id =~ ~r/^[0-9a-f]{8}$/
        after
          :telemetry.detach(:gateway_request_id_test)
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "returns a 401 when unauthorized" do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          {:ok, upstream} =
            Upstreams.create_upstream(%{
              scheme: "http",
              host: "should.not.be.called",
              port: 80,
              uris: ["/unauthorized"],
              authorize: true,
              error_content_type: "text",
              unauthorized_response: "boom"
            })

          Process.sleep(100)

          request = Finch.build(:get, "http://localhost:7777/unauthorized", [], "")

          assert {:ok, %Finch.Response{body: body, headers: headers, status: 401}} =
                   Finch.request(request, HttpClient)

          assert body == upstream.unauthorized_response

          assert Enum.any?(headers, fn
                   {"content-type", content_type} ->
                     upstream.error_content_type
                     |> Regex.compile!()
                     |> Regex.match?(content_type)

                   _ ->
                     false
                 end)
        after
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "returns a 403 when forbidden", %{access_token: access_token} do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          {:ok, upstream} =
            Upstreams.create_upstream(%{
              scheme: "http",
              host: "should.not.be.called",
              port: 80,
              uris: ["/forbidden"],
              authorize: true,
              required_scopes: %{"GET" => ["required"]},
              error_content_type: "text",
              forbidden_response: "boom"
            })

          Process.sleep(100)

          request =
            Finch.build(
              :get,
              "http://localhost:7777/forbidden",
              [{"authorization", "Bearer #{access_token.value}"}],
              ""
            )

          assert {:ok, %Finch.Response{body: body, headers: headers, status: 403}} =
                   Finch.request(request, HttpClient)

          assert body == upstream.forbidden_response

          assert Enum.any?(headers, fn
                   {"content-type", content_type} ->
                     upstream.error_content_type
                     |> Regex.compile!()
                     |> Regex.match?(content_type)

                   _ ->
                     false
                 end)
        after
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "returns a 429 when upstream rate limit is reached" do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          {:ok, upstream} =
            Upstreams.create_upstream(%{
              scheme: "http",
              host: "should.not.be.called",
              port: 80,
              uris: ["/limited"],
              rate_limit_enabled: true,
              rate_limit_count: 1,
              rate_limit_time_unit: "second",
              rate_limit_penality: 100,
              rate_limit_timeout: 1,
              rate_limit_memory_length: 50
            })

          key = {:gateway_upstream, upstream.id, ~c"127.0.0.1"}

          Agent.update(Counter, fn _counter ->
            %{key => List.duplicate(:os.system_time(:millisecond), 7)}
          end)

          Process.sleep(100)

          request = Finch.build(:get, "http://127.0.0.1:7777/limited", [], "")

          assert {:ok, %Finch.Response{body: "", status: 429}} =
                   Finch.request(request, HttpClient)
        after
          Agent.update(Counter, fn _counter -> %{} end)
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "returns response when authorized", %{access_token: access_token} do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          with_upstream_server(&teapot_response/1, fn port ->
            Upstreams.create_upstream(%{
              scheme: "http",
              host: "127.0.0.1",
              port: port,
              uris: ["/httpbin"],
              strip_uri: true,
              authorize: true,
              required_scopes: %{"GET" => ["test"]}
            })

            Process.sleep(100)

            request =
              Finch.build(
                :get,
                "http://localhost:7777/httpbin/status/418",
                [{"authorization", "Bearer #{access_token.value}"}],
                ""
              )

            assert {:ok, %Finch.Response{body: body, status: 418}} =
                     Finch.request(request, HttpClient)

            assert body =~ ~r/teapot/
          end)
        after
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "forwards authenticated Basic credentials with connection metadata" do
      with_basic_resource_owners(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          try do
            with_upstream_server(
              fn request ->
                [_, bearer] = Regex.run(~r/(?:^|\r\n)Authorization: Bearer ([^\r\n]+)/, request)

                assert {:ok, token} =
                         Boruta.Oauth.Authorization.AccessToken.authorize(value: bearer)

                assert token.sub == "user-id"
                assert token.client.id == Boruta.ClientsAdapter.public!().id

                assert request =~
                         "X-Forwarded-Authorization: Basic " <>
                           Base.encode64("alice:password")

                assert request =~
                         ~s(Forwarded: for=127.0.0.1;proto=http;host="localhost:7777")

                refute request =~ "spoofed"
                teapot_response(request)
              end,
              fn port ->
                Upstreams.create_upstream(%{
                  scheme: "http",
                  host: "127.0.0.1",
                  port: port,
                  uris: ["/basic"],
                  strip_uri: true,
                  authorize: true,
                  authorization_type: "http_basic",
                  forward_basic_auth_token: true
                })

                Process.sleep(100)

                authorization = "Basic " <> Base.encode64("alice:password")

                request =
                  Finch.build(
                    :get,
                    "http://localhost:7777/basic/status/418",
                    [
                      {"authorization", authorization},
                      {"forwarded", "for=spoofed"},
                      {"x-forwarded-authorization", "Bearer spoofed"}
                    ],
                    ""
                  )

                assert {:ok, %Finch.Response{body: body, status: 418}} =
                         Finch.request(request, HttpClient)

                assert body =~ ~r/teapot/
              end
            )
          after
            Repo.delete_all(Upstream)
          end
        end)
      end)
    end

    test "challenges missing HTTP Basic credentials" do
      with_basic_resource_owners(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          try do
            Upstreams.create_upstream(%{
              scheme: "http",
              host: "should.not.be.called",
              port: 80,
              uris: ["/basic"],
              authorize: true,
              authorization_type: "http_basic"
            })

            Process.sleep(100)

            request = Finch.build(:get, "http://localhost:7777/basic", [], "")

            assert {:ok, %Finch.Response{headers: headers, status: 401}} =
                     Finch.request(request, HttpClient)

            assert {"www-authenticate", ~s(Basic realm="Boruta gateway", charset="UTF-8")} in headers
          after
            Repo.delete_all(Upstream)
          end
        end)
      end)
    end

    test "logs successful requests" do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          parent = self()
          handler_id = :gateway_successful_request_log_test

          :telemetry.attach(
            handler_id,
            [:boruta_gateway, :request, :stop],
            fn _event, measurements, metadata, _config ->
              send(parent, {:gateway_request_log, measurements, metadata})
            end,
            :ok
          )

          with_upstream_server(&teapot_response/1, fn port ->
            Upstreams.create_upstream(%{
              scheme: "http",
              host: "127.0.0.1",
              port: port,
              uris: ["/httpbin"],
              strip_uri: true
            })

            Process.sleep(100)

            request = Finch.build(:get, "http://localhost:7777/httpbin/status/418", [], "")

            assert {:ok, %Finch.Response{body: body, status: 418}} =
                     Finch.request(request, HttpClient)

            assert body =~ ~r/teapot/
            assert_receive {:gateway_request_log, %{duration: duration}, %{status: 418}}
            assert duration > 0
          end)
        after
          :telemetry.detach(:gateway_successful_request_log_test)
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "returns response when exact upstream uri is stripped" do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          with_upstream_server(&root_response/1, fn port ->
            Upstreams.create_upstream(%{
              scheme: "http",
              host: "127.0.0.1",
              port: port,
              uris: ["/httpbin"],
              strip_uri: true
            })

            Process.sleep(100)

            request = Finch.build(:get, "http://localhost:7777/httpbin", [], "")

            assert {:ok, %Finch.Response{body: body, status: 200}} =
                     Finch.request(request, HttpClient)

            assert body == "root"
          end)
        after
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "matches exact upstream uri with query string" do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          with_upstream_server(&query_string_response/1, fn port ->
            Upstreams.create_upstream(%{
              scheme: "http",
              host: "127.0.0.1",
              port: port,
              uris: ["/httpbin"],
              strip_uri: false
            })

            Process.sleep(100)

            request = Finch.build(:get, "http://localhost:7777/httpbin?status=200", [], "")

            assert {:ok, %Finch.Response{body: body, status: 200}} =
                     Finch.request(request, HttpClient)

            assert body == "query"
          end)
        after
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "logs request path without query string while forwarding the full target" do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          parent = self()
          handler_id = :gateway_queryless_log_path_test

          :telemetry.attach(
            handler_id,
            [:boruta_gateway, :request, :stop],
            fn _event, _measurements, metadata, _config ->
              send(parent, {:gateway_request_log, metadata})
            end,
            :ok
          )

          with_upstream_server(&query_string_response/1, fn port ->
            Upstreams.create_upstream(%{
              scheme: "http",
              host: "127.0.0.1",
              port: port,
              uris: ["/httpbin"],
              strip_uri: false
            })

            Process.sleep(100)

            request = Finch.build(:get, "http://localhost:7777/httpbin?status=200", [], "")

            assert {:ok, %Finch.Response{body: body, status: 200}} =
                     Finch.request(request, HttpClient)

            assert body == "query"
            assert_receive {:gateway_request_log, %{path: "/httpbin"}}
          end)
        after
          :telemetry.detach(:gateway_queryless_log_path_test)
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "logs request path without fragment" do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          parent = self()
          handler_id = :gateway_fragmentless_log_path_test

          :telemetry.attach(
            handler_id,
            [:boruta_gateway, :request, :stop],
            fn _event, _measurements, metadata, _config ->
              send(parent, {:gateway_request_log, metadata})
            end,
            :ok
          )

          {:ok, socket} =
            :gen_tcp.connect(
              ~c"localhost",
              7777,
              [:binary, {:packet, :raw}, {:active, false}],
              1_000
            )

          :ok =
            :gen_tcp.send(
              socket,
              "GET /fragmented#section HTTP/1.1\r\nHost: localhost\r\n\r\n"
            )

          assert {:ok, response} = :gen_tcp.recv(socket, 0, 1_000)
          assert response =~ "HTTP/1.1 404 Not Found"
          assert_receive {:gateway_request_log, %{path: "/fragmented"}}

          :gen_tcp.close(socket)
        after
          :telemetry.detach(:gateway_fragmentless_log_path_test)
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "returns response root uri stripped", %{access_token: access_token} do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          with_upstream_server(&teapot_response/1, fn port ->
            Upstreams.create_upstream(%{
              scheme: "http",
              host: "127.0.0.1",
              port: port,
              uris: ["/"],
              strip_uri: true,
              authorize: true,
              required_scopes: %{"GET" => ["test"]}
            })

            Process.sleep(100)

            request =
              Finch.build(
                :get,
                "http://localhost:7777/status/418",
                [{"authorization", "Bearer #{access_token.value}"}],
                ""
              )

            assert {:ok, %Finch.Response{body: body, status: 418}} =
                     Finch.request(request, HttpClient)

            assert body =~ ~r/teapot/
          end)
        after
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "strips upstream uri only from request line" do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          with_upstream_server(&request_line_rewrite_response/1, fn port ->
            Upstreams.create_upstream(%{
              scheme: "http",
              host: "127.0.0.1",
              port: port,
              uris: ["/httpbin"],
              strip_uri: true
            })

            Process.sleep(100)

            request =
              Finch.build(
                :post,
                "http://localhost:7777/httpbin/rewrite",
                [{"x-original-path", "/httpbin/rewrite"}],
                "/httpbin/rewrite"
              )

            assert {:ok, %Finch.Response{body: body, status: 200}} =
                     Finch.request(request, HttpClient)

            assert body == "rewritten"
          end)
        after
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "strips longest matching upstream uri" do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          with_upstream_server(&overlapping_uri_response/1, fn port ->
            Upstreams.create_upstream(%{
              scheme: "http",
              host: "127.0.0.1",
              port: port,
              uris: ["/api", "/api/v1"],
              strip_uri: true
            })

            Process.sleep(100)

            request = Finch.build(:get, "http://localhost:7777/api/v1/users", [], "")

            assert {:ok, %Finch.Response{body: body, status: 200}} =
                     Finch.request(request, HttpClient)

            assert body == "longest"
          end)
        after
          Repo.delete_all(Upstream)
        end
      end)
    end

    for flow <- ["authorization_code", "hybrid_code_id_token"] do
      @callback_flow flow
      test "forwards the #{flow} callback and the gateway-generated PKCE verifier" do
        alias Boruta.Oauth
        alias BorutaGateway.Authorization.OauthSession

        previous = Application.get_env(:boruta_gateway, :session_secret_key_base)
        Application.put_env(:boruta_gateway, :session_secret_key_base, String.duplicate("s", 64))

        on_exit(fn ->
          if previous,
            do: Application.put_env(:boruta_gateway, :session_secret_key_base, previous),
            else: Application.delete_env(:boruta_gateway, :session_secret_key_base)
        end)

        {:ok, listener} =
          :gen_tcp.listen(0, [:binary, {:packet, :raw}, {:active, false}, {:ip, {127, 0, 0, 1}}])

        on_exit(fn -> :gen_tcp.close(listener) end)
        {:ok, {_address, gateway_port}} = :inet.sockname(listener)
        authority = "127.0.0.1:#{gateway_port}"
        redirect_uri = "http://#{authority}/code-flow/callback"

        {:ok, client} =
          Admin.create_client(%{
            redirect_uris: [redirect_uri],
            supported_grant_types: ["authorization_code"],
            confidential: false,
            pkce: true
          })

        parent = self()

        with_upstream_server(
          fn request ->
            send(parent, {:upstream_callback, request})
            response_body("Callback accepted", content_type: "text/plain")
          end,
          fn port ->
            upstream = %Upstream{
              id: Ecto.UUID.generate(),
              scheme: "http",
              host: "127.0.0.1",
              port: port,
              uris: ["/code-flow"],
              authorize: true,
              authorization_type: "oauth_server_session",
              oauth_session_flow: @callback_flow,
              oauth_session_client_id: client.id,
              oauth_session_redirect_uri: redirect_uri,
              strip_uri: true
            }

            start_supervised!(
              {HttpGateway,
               listen_socket: listener, match_function: fn _, ["code-flow" | _] -> upstream end}
            )

            login =
              raw_gateway_request(
                "GET /code-flow/private?view=full HTTP/1.1\r\nHost: #{authority}\r\n\r\n",
                gateway_port
              )

            assert login =~ "HTTP/1.1 302 Found"
            [_, location] = Regex.run(~r/Location: ([^\r\n]+)/, login)
            [_, cookie] = Regex.run(~r/boruta_gateway_session=([^;]+)/, login)
            params = URI.decode_query(URI.parse(location).query)
            %{code_verifier: verifier, nonce: nonce} = OauthSession.decode_session(cookie)
            hybrid? = @callback_flow == "hybrid_code_id_token"

            request_params = %{
              client_id: client.id,
              redirect_uri: redirect_uri,
              state: params["state"],
              resource_owner: %Oauth.ResourceOwner{sub: Ecto.UUID.generate()},
              code_challenge: params["code_challenge"],
              code_challenge_method: params["code_challenge_method"]
            }

            request =
              if hybrid? do
                assert params["response_type"] == "code id_token"
                assert params["response_mode"] == "fragment"
                assert params["scope"] == "openid"
                assert params["nonce"] == nonce
                assert is_binary(nonce)

                bridge =
                  raw_gateway_request(
                    "GET /code-flow/callback HTTP/1.1\r\n" <>
                      "Host: #{authority}\r\nCookie: boruta_gateway_session=#{cookie}\r\n\r\n",
                    gateway_port
                  )

                assert bridge =~ "HTTP/1.1 200 OK"
                assert bridge =~ "form-action 'self'"
                assert bridge =~ ~s(src="/__implicit/hybrid-callback.js")

                struct!(
                  Oauth.HybridRequest,
                  Map.merge(request_params, %{
                    response_types: ["code", "id_token"],
                    nonce: nonce,
                    scope: "openid"
                  })
                )
              else
                assert params["response_type"] == "code"
                assert nonce == nil
                struct!(Oauth.CodeRequest, request_params)
              end

            assert {:ok, %{code: code} = tokens} = Oauth.Authorization.token(request)

            {method, body, extra_headers} =
              if hybrid? do
                response_url =
                  tokens
                  |> Oauth.AuthorizeResponse.from_tokens(request)
                  |> Oauth.AuthorizeResponse.redirect_to_url()

                assert %{"id_token" => id_token} =
                         URI.decode_query(URI.parse(response_url).fragment)

                body = URI.encode_query(%{id_token: id_token})

                {"POST", body,
                 "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: #{byte_size(body)}\r\n"}
              else
                {"GET", "", ""}
              end

            query = URI.encode_query(%{code: code.value, state: params["state"]})

            callback =
              raw_gateway_request(
                "#{method} /code-flow/callback?#{query} HTTP/1.1\r\n" <>
                  "Host: #{authority}\r\nCookie: boruta_gateway_session=#{cookie}; app=keep\r\n" <>
                  "X-Boruta-Code-Verifier: spoofed\r\nX-Boruta-Return-To: /spoofed\r\n" <>
                  "X-Boruta-Nonce: spoofed\r\n#{extra_headers}\r\n#{body}",
                gateway_port
              )

            assert callback =~ "HTTP/1.1 200 OK"
            assert_receive {:upstream_callback, request}
            assert request =~ "#{method} /callback?#{query} HTTP/1.1"
            assert request =~ "X-Boruta-Code-Verifier: #{verifier}"
            assert request =~ "X-Boruta-Return-To: /code-flow/private?view=full"
            assert request =~ "app=keep"
            refute request =~ "spoofed"
            refute request =~ "boruta_gateway_session"

            if hybrid? do
              assert request =~ "X-Boruta-Nonce: #{nonce}"
              assert raw_response_body(request) == body

              assert {:ok, %{id_token: %{value: id_token}}} =
                       Oauth.Authorization.token(%Oauth.AuthorizationCodeRequest{
                         client_id: client.id,
                         redirect_uri: redirect_uri,
                         code: code.value,
                         code_verifier: verifier
                       })

              assert {:ok, %{"nonce" => ^nonce}} = Joken.peek_claims(id_token)
            else
              refute request =~ "X-Boruta-Nonce:"
            end
          end
        )
      end
    end

    test "returns authorization header with introspected token when authorized", %{
      access_token: access_token
    } do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          with_upstream_server(&echo_headers_response/1, fn port ->
            {:ok, upstream} =
              Upstreams.create_upstream(%{
                scheme: "http",
                host: "127.0.0.1",
                port: port,
                uris: ["/httpbin"],
                strip_uri: true,
                authorize: true,
                required_scopes: %{"GET" => ["test"]},
                forwarded_token_signature_alg: "HS256"
              })

            Process.sleep(100)

            response =
              raw_gateway_request(
                "GET /httpbin/anything HTTP/1.1\r\n" <>
                  "Host: localhost:7777\r\n" <>
                  "AUTHORIZATION:BEARER #{access_token.value}\r\n\r\n"
              )

            assert response =~ "HTTP/1.1 200 OK"
            body = raw_response_body(response)

            assert %{
                     "headers" => %{
                       "Authorization" => authorization,
                       "X-Forwarded-Authorization" => forwarded_authorization
                     }
                   } = Jason.decode!(body)

            assert [_authorization_header, token] = Regex.run(~r/bearer (.+)/, authorization)
            signer = HttpGateway.signer(upstream)
            assert {:ok, claims} = HttpGateway.Token.verify(token, signer)
            assert claims["client_id"] == access_token.client.id
            assert claims["value"] == access_token.value

            assert forwarded_authorization == "BEARER #{access_token.value}"
          end)
        after
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "returns close-delimited response without content length" do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          with_upstream_server(&close_delimited_response/1, fn port ->
            Upstreams.create_upstream(%{
              scheme: "http",
              host: "127.0.0.1",
              port: port,
              uris: ["/close-delimited"]
            })

            Process.sleep(100)

            request = Finch.build(:get, "http://localhost:7777/close-delimited", [], "")

            assert {:ok, %Finch.Response{body: "close-delimited", status: 200}} =
                     Finch.request(request, HttpClient)
          end)
        after
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "closes malformed content length responses without crashing" do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          with_upstream_server(&malformed_content_length_response/1, fn port ->
            Upstreams.create_upstream(%{
              scheme: "http",
              host: "127.0.0.1",
              port: port,
              uris: ["/bad-content-length"]
            })

            Process.sleep(100)

            response =
              raw_gateway_request(
                "GET /bad-content-length HTTP/1.1\r\n" <>
                  "Host: localhost:7777\r\n\r\n"
              )

            assert response =~ "HTTP/1.1 200 OK"
            assert raw_response_body(response) == "bad-content-length"
          end)
        after
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "returns bodyless response without content length" do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          with_upstream_server(&no_content_response/1, fn port ->
            Upstreams.create_upstream(%{
              scheme: "http",
              host: "127.0.0.1",
              port: port,
              uris: ["/no-content"]
            })

            Process.sleep(100)

            request = Finch.build(:get, "http://localhost:7777/no-content", [], "")

            assert {:ok, %Finch.Response{body: "", status: 204}} =
                     Finch.request(request, HttpClient)
          end)
        after
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "forwards HEAD requests" do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          with_upstream_server(&head_response/1, fn port ->
            Upstreams.create_upstream(%{
              scheme: "http",
              host: "127.0.0.1",
              port: port,
              uris: ["/head"]
            })

            Process.sleep(100)

            request = Finch.build(:head, "http://localhost:7777/head", [], "")

            assert {:ok, %Finch.Response{body: "", status: 200}} =
                     Finch.request(request, HttpClient)
          end)
        after
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "returns chunked response" do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          with_upstream_server(&chunked_response/1, fn port ->
            Upstreams.create_upstream(%{
              scheme: "http",
              host: "127.0.0.1",
              port: port,
              uris: ["/chunked"]
            })

            Process.sleep(100)

            request = Finch.build(:get, "http://localhost:7777/chunked", [], "")

            assert {:ok, %Finch.Response{body: "hello", status: 200}} =
                     Finch.request(request, HttpClient)
          end)
        after
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "does not forward hop-by-hop request headers" do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          with_upstream_server(&echo_headers_response/1, fn port ->
            Upstreams.create_upstream(%{
              scheme: "http",
              host: "127.0.0.1",
              port: port,
              uris: ["/headers"]
            })

            Process.sleep(100)

            request =
              Finch.build(
                :get,
                "http://localhost:7777/headers",
                [
                  {"connection", "keep-alive"},
                  {"keep-alive", "timeout=5"},
                  {"upgrade", "websocket"},
                  {"x-forwarded-authorization", "bearer stale"}
                ],
                ""
              )

            assert {:ok, %Finch.Response{body: body, status: 200}} =
                     Finch.request(request, HttpClient)

            assert %{"headers" => headers} = Jason.decode!(body)
            refute Map.has_key?(headers, "Connection")
            refute Map.has_key?(headers, "Keep-Alive")
            refute Map.has_key?(headers, "Upgrade")
            refute Map.has_key?(headers, "X-Forwarded-Authorization")
            assert headers["Host"] == "127.0.0.1"
          end)
        after
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "does not forward hop-by-hop response headers" do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          with_upstream_server(&response_headers_cleanup_response/1, fn port ->
            Upstreams.create_upstream(%{
              scheme: "http",
              host: "127.0.0.1",
              port: port,
              uris: ["/response-headers"]
            })

            Process.sleep(100)

            request = Finch.build(:get, "http://localhost:7777/response-headers", [], "")

            assert {:ok, %Finch.Response{body: "headers-cleaned", headers: headers, status: 200}} =
                     Finch.request(request, HttpClient)

            header_names = Enum.map(headers, fn {name, _value} -> name end)
            refute "connection" in header_names
            refute "keep-alive" in header_names
            refute "strict-transport-security" in header_names
            refute "upgrade" in header_names
          end)
        after
          Repo.delete_all(Upstream)
        end
      end)
    end
  end

  describe "requests (from configuration file)" do
    setup do
      {:ok, %Boruta.Ecto.Client{id: client_id}} = Admin.create_client(%{})

      {:ok, access_token} =
        AccessTokensAdapter.create(
          %{
            client: ClientsAdapter.get_client(client_id),
            scope: "test"
          },
          []
        )

      {:ok, access_token: access_token}
    end

    test "returns a 404 when no upstream found" do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          configuration_file_path =
            :code.priv_dir(:boruta_gateway)
            |> Path.join("/test/configuration_files/not_found.yml")

          ConfigurationLoader.from_file!(configuration_file_path)

          Process.sleep(100)

          request = Finch.build(:get, "http://localhost:7777/no_upstream", [], "")

          assert {:ok, %Finch.Response{body: body, status: 404}} =
                   Finch.request(request, HttpClient)

          assert body == "No upstream has been found corresponding to the given request."
        after
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "returns a 401 when unauthorized" do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          configuration_file_path =
            :code.priv_dir(:boruta_gateway)
            |> Path.join("/test/configuration_files/unauthorized.yml")

          ConfigurationLoader.from_file!(configuration_file_path)

          Process.sleep(100)

          request = Finch.build(:get, "http://localhost:7777/unauthorized", [], "")

          assert {:ok, %Finch.Response{body: body, headers: headers, status: 401}} =
                   Finch.request(request, HttpClient)

          assert body == "boom"

          assert Enum.any?(headers, fn
                   {"content-type", content_type} ->
                     Regex.match?(~r/text/, content_type)

                   _ ->
                     false
                 end)
        after
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "returns a 403 when forbidden", %{access_token: access_token} do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          configuration_file_path =
            :code.priv_dir(:boruta_gateway)
            |> Path.join("/test/configuration_files/forbidden.yml")

          ConfigurationLoader.from_file!(configuration_file_path)

          Process.sleep(100)

          request =
            Finch.build(
              :get,
              "http://localhost:7777/forbidden",
              [{"authorization", "Bearer #{access_token.value}"}],
              ""
            )

          assert {:ok, %Finch.Response{body: body, headers: headers, status: 403}} =
                   Finch.request(request, HttpClient)

          assert body == "boom"

          assert Enum.any?(headers, fn
                   {"content-type", content_type} ->
                     Regex.match?(~r/text/, content_type)

                   _ ->
                     false
                 end)
        after
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "returns response when authorized", %{access_token: access_token} do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          with_upstream_server(&teapot_response/1, fn port ->
            configuration_file_path = authorized_configuration_file(port)

            ConfigurationLoader.from_file!(configuration_file_path)

            Process.sleep(100)

            request =
              Finch.build(
                :get,
                "http://localhost:7777/httpbin/status/418",
                [{"authorization", "Bearer #{access_token.value}"}],
                ""
              )

            assert {:ok, %Finch.Response{body: body, status: 418}} =
                     Finch.request(request, HttpClient)

            assert body =~ ~r/teapot/
          end)
        after
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "returns authorization header with introspected token when authorized", %{
      access_token: access_token
    } do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          with_upstream_server(&echo_headers_response/1, fn port ->
            configuration_file_path = authorized_configuration_file(port, introspect: true)

            ConfigurationLoader.from_file!(configuration_file_path)

            Process.sleep(100)

            request =
              Finch.build(
                :get,
                "http://localhost:7777/httpbin/anything",
                [{"authorization", "bearer #{access_token.value}"}],
                ""
              )

            assert {:ok, %Finch.Response{body: body, status: 200}} =
                     Finch.request(request, HttpClient)

            assert %{
                     "headers" => %{
                       "Authorization" => authorization,
                       "X-Forwarded-Authorization" => forwarded_authorization
                     }
                   } = Jason.decode!(body)

            assert [_authorization_header, token] = Regex.run(~r/bearer (.+)/, authorization)

            upstream = Repo.all(Upstream) |> List.first()
            signer = HttpGateway.signer(upstream)
            assert {:ok, claims} = HttpGateway.Token.verify(token, signer)
            assert claims["client_id"] == access_token.client.id
            assert claims["value"] == access_token.value

            assert forwarded_authorization == "bearer #{access_token.value}"
          end)
        after
          Repo.delete_all(Upstream)
        end
      end)
    end
  end

  describe "sidecar requests" do
    setup do
      {:ok, %Boruta.Ecto.Client{id: client_id}} = Admin.create_client(%{})

      {:ok, access_token} =
        AccessTokensAdapter.create(
          %{
            client: ClientsAdapter.get_client(client_id),
            scope: "test"
          },
          []
        )

      {:ok, access_token: access_token}
    end

    test "returns a 404 when no upstream found" do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          Upstreams.create_upstream(%{
            node_name: ConfigurationLoader.node_name(),
            scheme: "http",
            host: "should.not.be.called",
            port: 80,
            uris: ["/upstream"]
          })

          Process.sleep(100)

          request = Finch.build(:get, "http://localhost:7778/no_upstream", [], "")

          assert {:ok, %Finch.Response{body: body, status: 404}} =
                   Finch.request(request, HttpClient)

          assert body == "No upstream has been found corresponding to the given request."
        after
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "returns a 401 when unauthorized" do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          {:ok, upstream} =
            Upstreams.create_upstream(%{
              node_name: ConfigurationLoader.node_name(),
              scheme: "http",
              host: "should.not.be.called",
              port: 80,
              uris: ["/unauthorized"],
              authorize: true,
              error_content_type: "text",
              unauthorized_response: "boom"
            })

          Process.sleep(100)

          request = Finch.build(:get, "http://localhost:7778/unauthorized", [], "")

          assert {:ok, %Finch.Response{body: body, headers: headers, status: 401}} =
                   Finch.request(request, HttpClient)

          assert body == upstream.unauthorized_response

          assert Enum.any?(headers, fn
                   {"content-type", content_type} ->
                     upstream.error_content_type
                     |> Regex.compile!()
                     |> Regex.match?(content_type)

                   _ ->
                     false
                 end)
        after
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "returns a 403 when forbidden", %{access_token: access_token} do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          {:ok, upstream} =
            Upstreams.create_upstream(%{
              node_name: ConfigurationLoader.node_name(),
              scheme: "http",
              host: "should.not.be.called",
              port: 80,
              uris: ["/forbidden"],
              authorize: true,
              required_scopes: %{"GET" => ["required"]},
              error_content_type: "text",
              forbidden_response: "boom"
            })

          Process.sleep(100)

          request =
            Finch.build(
              :get,
              "http://localhost:7778/forbidden",
              [{"authorization", "Bearer #{access_token.value}"}],
              ""
            )

          assert {:ok, %Finch.Response{body: body, headers: headers, status: 403}} =
                   Finch.request(request, HttpClient)

          assert body == upstream.forbidden_response

          assert Enum.any?(headers, fn
                   {"content-type", content_type} ->
                     upstream.error_content_type
                     |> Regex.compile!()
                     |> Regex.match?(content_type)

                   _ ->
                     false
                 end)
        after
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "returns response when authorized", %{access_token: access_token} do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          with_upstream_server(&teapot_response/1, fn port ->
            Upstreams.create_upstream(%{
              node_name: ConfigurationLoader.node_name(),
              scheme: "http",
              host: "127.0.0.1",
              port: port,
              uris: ["/httpbin"],
              strip_uri: true,
              authorize: true,
              required_scopes: %{"GET" => ["test"]}
            })

            Process.sleep(100)

            request =
              Finch.build(
                :get,
                "http://localhost:7778/httpbin/status/418",
                [{"authorization", "Bearer #{access_token.value}"}],
                ""
              )

            assert {:ok, %Finch.Response{body: body, status: 418}} =
                     Finch.request(request, HttpClient)

            assert body =~ ~r/teapot/
          end)
        after
          Repo.delete_all(Upstream)
        end
      end)
    end

    test "returns authorization header with introspected token when authorized", %{
      access_token: access_token
    } do
      Sandbox.unboxed_run(Repo, fn ->
        try do
          with_upstream_server(&echo_headers_response/1, fn port ->
            {:ok, upstream} =
              Upstreams.create_upstream(%{
                node_name: ConfigurationLoader.node_name(),
                scheme: "http",
                host: "127.0.0.1",
                port: port,
                uris: ["/httpbin"],
                strip_uri: true,
                authorize: true,
                required_scopes: %{"GET" => ["test"]},
                forwarded_token_signature_alg: "HS256"
              })

            Process.sleep(100)

            request =
              Finch.build(
                :get,
                "http://localhost:7778/httpbin/anything",
                [{"authorization", "bearer #{access_token.value}"}],
                ""
              )

            assert {:ok, %Finch.Response{body: body, status: 200}} =
                     Finch.request(request, HttpClient)

            assert %{
                     "headers" => %{
                       "Authorization" => authorization,
                       "X-Forwarded-Authorization" => forwarded_authorization
                     }
                   } = Jason.decode!(body)

            assert [_authorization_header, token] = Regex.run(~r/bearer (.+)/, authorization)
            signer = HttpGateway.signer(upstream)
            assert {:ok, claims} = HttpGateway.Token.verify(token, signer)
            assert claims["client_id"] == access_token.client.id
            assert claims["value"] == access_token.value

            assert forwarded_authorization == "bearer #{access_token.value}"
          end)
        after
          Repo.delete_all(Upstream)
        end
      end)
    end
  end

  describe "response completion" do
    setup do
      directory =
        Path.join(System.tmp_dir!(), "boruta-head-response-#{System.unique_integer([:positive])}")

      File.mkdir_p!(directory)
      File.chmod!(directory, 0o700)
      on_exit(fn -> File.rm_rf!(directory) end)
      cert = Path.join(directory, "certificate.pem")
      key = Path.join(directory, "key.pem")

      {_, 0} =
        System.cmd(
          "openssl",
          [
            "req",
            "-x509",
            "-newkey",
            "rsa:2048",
            "-nodes",
            "-days",
            "1",
            "-subj",
            "/CN=localhost",
            "-keyout",
            key,
            "-out",
            cert
          ],
          stderr_to_stdout: true
        )

      {:ok, ssl_options: Certificate.ssl_options(cert, key)}
    end

    setup %{gateway: gateway, transport: transport, ssl_options: ssl_options} do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      on_exit(fn -> :gen_tcp.close(listener) end)
      {:ok, {_, upstream_port}} = :inet.sockname(listener)

      upstream = %Upstream{
        id: Ecto.UUID.generate(),
        scheme: "http",
        host: "127.0.0.1",
        port: upstream_port,
        uris: ["/"],
        strip_uri: false,
        authorize: false
      }

      {:ok, spare} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, {_, port}} = :inet.sockname(spare)
      :gen_tcp.close(spare)
      options = [port: port, num_acceptors: 1, match_function: fn _, _ -> upstream end]

      options =
        if transport == :ssl,
          do: options ++ [ssl_options: ssl_options, verify_client_certificate: false],
          else: options

      start_supervised!(%{
        id: :gateway,
        start: {Module.concat(gateway, Server), :start, [options]}
      })

      socket_options =
        [:binary, active: false] ++ if(transport == :ssl, do: [verify: :verify_none], else: [])

      {:ok, socket} = transport.connect(~c"127.0.0.1", port, socket_options, 1_000)
      on_exit(fn -> transport.close(socket) end)

      {:ok, listener: listener, socket: socket}
    end

    for {gateway, transport} <- [{HttpGateway, :gen_tcp}, {HttpsGateway, :ssl}] do
      @transport transport

      for {framing, headers} <- [
            {"content length", "Content-Length: 1159\r\n"},
            {"chunked encoding", "Transfer-Encoding: chunked\r\n"},
            {"no body framing", ""}
          ] do
        @headers headers
        @tag gateway: gateway, transport: transport
        test "#{gateway} completes HEAD with #{framing} while the upstream stays open", context do
          upstream = send_request(context, "HEAD")

          # Wait for the entire header block before completing a fragmented response.
          :ok = :gen_tcp.send(upstream, "HTTP/1.1 200 OK\r\n" <> @headers)
          assert {:error, :timeout} = @transport.recv(context.socket, 0, 50)
          :ok = :gen_tcp.send(upstream, "\r\n")

          response = recv_until_closed(@transport, context.socket)
          assert response =~ "HTTP/1.1 200 OK\r\n"
          assert response =~ @headers
          assert [_headers, ""] = String.split(response, "\r\n\r\n", parts: 2)
          assert {:error, :closed} = :gen_tcp.recv(upstream, 0, 1_000)
        end
      end

      @tag gateway: gateway, transport: transport
      test "#{gateway} still waits for a GET response body", context do
        upstream = send_request(context, "GET")
        :ok = :gen_tcp.send(upstream, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n")

        assert {:ok, headers} = @transport.recv(context.socket, 0, 1_000)
        assert headers =~ "HTTP/1.1 200 OK"
        assert {:error, :timeout} = @transport.recv(context.socket, 0, 50)

        :ok = :gen_tcp.send(upstream, "hello")
        assert recv_until_closed(@transport, context.socket) == "hello"
        assert {:error, :closed} = :gen_tcp.recv(upstream, 0, 1_000)
      end
    end
  end

  defp send_request(%{transport: transport, socket: socket, listener: listener}, method) do
    :ok = transport.send(socket, "#{method} /head HTTP/1.1\r\nHost: gateway.test\r\n\r\n")
    {:ok, upstream} = :gen_tcp.accept(listener, 1_000)
    on_exit(fn -> :gen_tcp.close(upstream) end)
    assert {:ok, request} = :gen_tcp.recv(upstream, 0, 1_000)
    assert request =~ "#{method} /head HTTP/1.1\r\n"
    upstream
  end

  defp recv_until_closed(transport, socket, response \\ "") do
    case transport.recv(socket, 0, 1_000) do
      {:ok, payload} ->
        recv_until_closed(transport, socket, response <> payload)

      {:error, :closed} ->
        response

      other ->
        flunk("expected the gateway to close the completed response, got: #{inspect(other)}")
    end
  end

  defp with_upstream_server(response_fun, test_fun) do
    {:ok, listen_socket} =
      :gen_tcp.listen(0, [
        :binary,
        {:packet, :raw},
        {:active, false},
        {:ip, {127, 0, 0, 1}},
        {:reuseaddr, true}
      ])

    {:ok, {_address, port}} = :inet.sockname(listen_socket)

    task =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listen_socket)
        {:ok, request} = :gen_tcp.recv(socket, 0, 1_000)
        request = complete_upstream_request(socket, request)
        :ok = :gen_tcp.send(socket, response_fun.(request))
        :gen_tcp.close(socket)
        :gen_tcp.close(listen_socket)
      end)

    try do
      test_fun.(port)
      Task.await(task, 1_000)
    after
      :gen_tcp.close(listen_socket)
      Task.shutdown(task, :brutal_kill)
    end
  end

  defp complete_upstream_request(socket, request) do
    with [headers, body] <- String.split(request, "\r\n\r\n", parts: 2),
         [_, content_length] <- Regex.run(~r/^content-length: (\d+)\r?$/im, headers),
         remaining when remaining > 0 <- String.to_integer(content_length) - byte_size(body) do
      {:ok, rest} = :gen_tcp.recv(socket, remaining, 1_000)
      request <> rest
    else
      _ -> request
    end
  end

  defp raw_gateway_request(request, port \\ 7777) do
    {:ok, socket} =
      :gen_tcp.connect(~c"localhost", port, [:binary, {:packet, :raw}, {:active, false}], 1_000)

    :ok = :gen_tcp.send(socket, request)
    response = recv_all(socket, "")
    :gen_tcp.close(socket)

    response
  end

  defp recv_all(socket, response) do
    case :gen_tcp.recv(socket, 0, 1_000) do
      {:ok, payload} -> recv_all(socket, response <> payload)
      {:error, :closed} -> response
      {:error, :timeout} -> response
    end
  end

  defp raw_response_body(response) do
    [_headers, body] = String.split(response, "\r\n\r\n", parts: 2)
    body
  end

  defp teapot_response(request) do
    assert request =~ "GET /status/418 HTTP/1.1"

    response_body("I'm a teapot", status: "418 I'm a teapot", content_type: "text/plain")
  end

  defp root_response(request) do
    assert request =~ "GET / HTTP/1.1"

    response_body("root", content_type: "text/plain")
  end

  defp query_string_response(request) do
    assert request =~ "GET /httpbin?status=200 HTTP/1.1"

    response_body("query", content_type: "text/plain")
  end

  defp request_line_rewrite_response(request) do
    assert request =~ "POST /rewrite HTTP/1.1"
    assert request =~ ~r/x-original-path: \/httpbin\/rewrite/i

    assert [_headers, body] = String.split(request, "\r\n\r\n", parts: 2)
    assert body == "/httpbin/rewrite"

    response_body("rewritten", content_type: "text/plain")
  end

  defp overlapping_uri_response(request) do
    assert request =~ "GET /users HTTP/1.1"
    refute request =~ "GET /v1/users HTTP/1.1"

    response_body("longest", content_type: "text/plain")
  end

  defp echo_headers_response(request) do
    body = Jason.encode!(%{"headers" => request_headers(request)})

    response_body(body, content_type: "application/json")
  end

  defp close_delimited_response(request) do
    assert request =~ "GET /close-delimited HTTP/1.1"

    "HTTP/1.1 200 OK\r\n" <>
      "Content-Type: text/plain\r\n\r\n" <>
      "close-delimited"
  end

  defp malformed_content_length_response(request) do
    assert request =~ "GET /bad-content-length HTTP/1.1"

    "HTTP/1.1 200 OK\r\n" <>
      "Content-Type: text/plain\r\n" <>
      "Content-Length: nope\r\n\r\n" <>
      "bad-content-length"
  end

  defp no_content_response(request) do
    assert request =~ "GET /no-content HTTP/1.1"

    "HTTP/1.1 204 No Content\r\n\r\n"
  end

  defp head_response(request) do
    assert request =~ "HEAD /head HTTP/1.1"

    response_body("", content_type: "text/plain")
  end

  defp chunked_response(request) do
    assert request =~ "GET /chunked HTTP/1.1"

    "HTTP/1.1 200 OK\r\n" <>
      "Transfer-Encoding: chunked\r\n\r\n" <>
      "5\r\nhello\r\n" <>
      "0\r\n\r\n"
  end

  defp response_headers_cleanup_response(request) do
    assert request =~ "GET /response-headers HTTP/1.1"

    "HTTP/1.1 200 OK\r\n" <>
      "Connection: keep-alive\r\n" <>
      "Keep-Alive: timeout=5\r\n" <>
      "Strict-Transport-Security: max-age=31536000\r\n" <>
      "Upgrade: websocket\r\n" <>
      "Content-Type: text/plain\r\n" <>
      "Content-Length: 15\r\n\r\n" <>
      "headers-cleaned"
  end

  defp response_body(body, options) do
    status = Keyword.get(options, :status, "200 OK")
    content_type = Keyword.fetch!(options, :content_type)

    "HTTP/1.1 #{status}\r\n" <>
      "Content-Type: #{content_type}\r\n" <>
      "Content-Length: #{byte_size(body)}\r\n\r\n" <>
      body
  end

  defp request_headers(request) do
    request
    |> String.split("\r\n\r\n", parts: 2)
    |> List.first()
    |> String.split("\r\n")
    |> Enum.drop(1)
    |> Enum.reduce(%{}, fn header, headers ->
      case String.split(header, ": ", parts: 2) do
        [name, value] -> Map.put(headers, name, value)
        _ -> headers
      end
    end)
  end

  defp with_basic_resource_owners(fun) do
    previous_public = ClientStore.get_public()
    {:ok, client} = Admin.create_client(%{access_token_ttl: 3600})
    public = ClientsAdapter.get_client(client.id)
    {:ok, ^public} = ClientStore.put_public(public)

    previous_adapter =
      Application.get_env(:boruta_gateway, :basic_authorization_resource_owners)

    Application.put_env(
      :boruta_gateway,
      :basic_authorization_resource_owners,
      BasicResourceOwners
    )

    try do
      fun.()
    after
      case previous_public do
        {:ok, client} -> ClientStore.put_public(client)
        _ -> ClientStore.invalidate_public()
      end

      if previous_adapter do
        Application.put_env(
          :boruta_gateway,
          :basic_authorization_resource_owners,
          previous_adapter
        )
      else
        Application.delete_env(:boruta_gateway, :basic_authorization_resource_owners)
      end
    end
  end

  defp authorized_configuration_file(port, options \\ []) do
    introspect? = Keyword.get(options, :introspect, false)

    forwarded_token_signature_alg =
      if introspect?, do: ~s|      forwarded_token_signature_alg: "HS256"\n|, else: ""

    path = Path.join(System.tmp_dir!(), "boruta_gateway_authorized_#{port}.yml")

    File.write!(path, """
    ---
    configuration:
      gateway:
        - host: "127.0.0.1"
          port: #{port}
          uris: ["/httpbin"]
          scheme: "http"
          strip_uri: true
          authorize: true
          required_scopes:
            GET: ["test"]
    #{forwarded_token_signature_alg}\
    """)

    path
  end
end
