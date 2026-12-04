defmodule BorutaAdminWeb.UpstreamControllerTest do
  use BorutaAdminWeb.ConnCase, async: false

  alias BorutaGateway.ConfigurationLoader
  alias BorutaGateway.Upstreams
  alias BorutaGateway.Upstreams.Upstream

  @create_attrs %{
    virtual_host: "virtual.host.test",
    scheme: "https",
    host: "host.test",
    port: 7777,
    authorization_type: "http_basic",
    mtls_enabled: true,
    rate_limit_enabled: true,
    rate_limit_count: 20,
    rate_limit_time_unit: "minute",
    rate_limit_penality: 1_000,
    rate_limit_timeout: 10_000,
    rate_limit_memory_length: 10
  }
  @update_attrs %{
    host: "host.update"
  }
  @invalid_attrs %{
    host: nil
  }

  def fixture(:upstream) do
    {:ok, upstream} = Upstreams.create_upstream(@create_attrs)
    upstream
  end

  setup %{conn: conn} do
    {:ok, conn: put_req_header(conn, "accept", "application/json")}
  end

  # TODO test sub restriction
  test "returns a 401", %{conn: conn} do
    assert conn
           |> get(Routes.admin_upstream_path(conn, :index))
           |> json_response(401) == %{
             "code" => "UNAUTHORIZED",
             "message" => "You are unauthorized to access this resource.",
             "errors" => %{
               "resource" => ["you are unauthorized to access this resource."]
             }
           }

    assert conn
           |> post(Routes.admin_upstream_path(conn, :create))
           |> json_response(401) == %{
             "code" => "UNAUTHORIZED",
             "message" => "You are unauthorized to access this resource.",
             "errors" => %{
               "resource" => ["you are unauthorized to access this resource."]
             }
           }

    assert conn
           |> patch(Routes.admin_upstream_path(conn, :update, "id"))
           |> json_response(401) == %{
             "code" => "UNAUTHORIZED",
             "message" => "You are unauthorized to access this resource.",
             "errors" => %{
               "resource" => ["you are unauthorized to access this resource."]
             }
           }

    assert conn
           |> delete(Routes.admin_upstream_path(conn, :delete, "id"))
           |> json_response(401) == %{
             "code" => "UNAUTHORIZED",
             "message" => "You are unauthorized to access this resource.",
             "errors" => %{
               "resource" => ["you are unauthorized to access this resource."]
             }
           }
  end

  describe "with bad scope" do
    @tag authorized: ["bad:scope"]
    test "returns a 403", %{conn: conn} do
      assert conn
             |> get(Routes.admin_upstream_path(conn, :index))
             |> json_response(403) == %{
               "code" => "FORBIDDEN",
               "message" => "You are forbidden to access this resource.",
               "errors" => %{
                 "resource" => ["you are forbidden to access this resource."]
               }
             }

      assert conn
             |> post(Routes.admin_upstream_path(conn, :create))
             |> json_response(403) == %{
               "code" => "FORBIDDEN",
               "message" => "You are forbidden to access this resource.",
               "errors" => %{
                 "resource" => ["you are forbidden to access this resource."]
               }
             }

      assert conn
             |> patch(Routes.admin_upstream_path(conn, :update, "id"))
             |> json_response(403) == %{
               "code" => "FORBIDDEN",
               "message" => "You are forbidden to access this resource.",
               "errors" => %{
                 "resource" => ["you are forbidden to access this resource."]
               }
             }

      assert conn
             |> delete(Routes.admin_upstream_path(conn, :delete, "id"))
             |> json_response(403) == %{
               "code" => "FORBIDDEN",
               "message" => "You are forbidden to access this resource.",
               "errors" => %{
                 "resource" => ["you are forbidden to access this resource."]
               }
             }
    end
  end

  describe "index" do
    @tag authorized: ["upstreams:manage:all"]
    test "lists all upstreams", %{conn: conn} do
      conn = get(conn, Routes.admin_upstream_path(conn, :index))
      assert json_response(conn, 200)["data"] == %{}
    end
  end

  describe "node_list" do
    @tag authorized: ["upstreams:manage:all"]
    test "lists all boruta nodes", %{conn: conn} do
      configuration_file_path =
        :code.priv_dir(:boruta_gateway)
        |> Path.join("/test/configuration_files/full_configuration.yml")

      Application.put_env(:boruta_gateway, :configuration_path, configuration_file_path)
      Application.delete_env(ConfigurationLoader, :node_name)

      conn = get(conn, Routes.admin_upstream_path(conn, :node_list))
      assert json_response(conn, 200)["data"] == ["full-configuration"]
    end

    @tag authorized: ["upstreams:manage:all"]
    test "lists all boruta nodes from config", %{conn: conn} do
      configuration_file_path =
        :code.priv_dir(:boruta_gateway)
        |> Path.join("/test/configuration_files/full_configuration.yml")

      Application.put_env(:boruta_gateway, :configuration_path, configuration_file_path)
      Application.delete_env(ConfigurationLoader, :node_name)

      conn = get(conn, Routes.admin_upstream_path(conn, :node_list))
      assert json_response(conn, 200)["data"] == ["full-configuration"]
    end
  end

  describe "create upstream" do
    @tag authorized: ["upstreams:manage:all"]
    test "renders upstream when data is valid", %{conn: conn} do
      conn = post(conn, Routes.admin_upstream_path(conn, :create), upstream: @create_attrs)

      assert %{
               "id" => _id,
               "virtual_host" => "virtual.host.test",
               "authorization_type" => "http_basic",
               "oauth_session_flow" => "verifiable_presentation",
               "mtls_enabled" => true,
               "rate_limit_enabled" => true,
               "rate_limit_count" => 20,
               "rate_limit_time_unit" => "minute",
               "rate_limit_penality" => 1_000,
               "rate_limit_timeout" => 10_000,
               "rate_limit_memory_length" => 10
             } = json_response(conn, 201)["data"]
    end

    @tag authorized: ["upstreams:manage:all"]
    test "renders errors when data is invalid", %{conn: conn} do
      conn = post(conn, Routes.admin_upstream_path(conn, :create), upstream: @invalid_attrs)
      assert json_response(conn, 422)["errors"] != %{}
    end

    @tag authorized: ["upstreams:manage:all"]
    test "accepts an OpenAPI definition but returns only model configuration", %{conn: conn} do
      openapi = Jason.encode!(%{"openapi" => "3.0.0", "paths" => %{}})

      conn =
        post(conn, Routes.admin_upstream_path(conn, :create),
          upstream:
            Map.merge(@create_attrs, %{
              noise_cancelling_enabled: true,
              openapi_spec: openapi
            })
        )

      data = json_response(conn, 201)["data"]
      assert data["noise_cancelling_enabled"]
      assert data["noise_cancelling_configured"]
      refute Map.has_key?(data, "openapi_spec")
      refute Map.has_key?(data, "noise_cancelling_model")
    end
  end

  describe "update upstream" do
    setup %{conn: conn} do
      upstream = fixture(:upstream)

      {:ok, conn: conn, upstream: upstream}
    end

    @tag authorized: ["upstreams:manage:all"]
    test "saves and reloads the OAuth session flow", %{conn: conn, upstream: upstream} do
      path = Routes.admin_upstream_path(conn, :update, upstream)

      for flow <- ["implicit", "verifiable_presentation", "wallet_initiated_presentation"] do
        updated =
          put(conn, path,
            upstream: %{authorization_type: "oauth_session", oauth_session_flow: flow}
          )

        assert %{"oauth_session_flow" => ^flow} = json_response(updated, 200)["data"]
        shown = get(conn, Routes.admin_upstream_path(conn, :show, upstream))
        assert %{"oauth_session_flow" => ^flow} = json_response(shown, 200)["data"]
      end

      invalid = put(conn, path, upstream: %{oauth_session_flow: "invalid"})
      assert json_response(invalid, 422)["errors"]["oauth_session_flow"]
    end

    @tag authorized: ["upstreams:manage:all"]
    test "saves, reloads and clears the session wallet URI", %{conn: conn, upstream: upstream} do
      path = Routes.admin_upstream_path(conn, :update, upstream)
      uri = "https://wallet.example.com/authorize"
      updated = put(conn, path, upstream: %{oauth_session_wallet_uri: uri})
      assert json_response(updated, 200)["data"]["oauth_session_wallet_uri"] == uri
      shown = get(conn, Routes.admin_upstream_path(conn, :show, upstream))
      assert json_response(shown, 200)["data"]["oauth_session_wallet_uri"] == uri
      cleared = put(conn, path, upstream: %{oauth_session_wallet_uri: ""})
      assert json_response(cleared, 200)["data"]["oauth_session_wallet_uri"] == nil

      invalid = put(conn, path, upstream: %{oauth_session_wallet_uri: "/relative"})
      assert json_response(invalid, 422)["errors"]["oauth_session_wallet_uri"]
    end

    for flow <- [
          "authorization_code",
          "hybrid_code_id_token",
          "verifier_initiated_hybrid_presentation",
          "wallet_initiated_hybrid_presentation"
        ] do
      @upstream_code_flow flow
      @tag authorized: ["upstreams:manage:all"]
      test "saves the upstream #{flow} settings", %{conn: conn, upstream: upstream} do
        path = Routes.admin_upstream_path(conn, :update, upstream)
        client_id = Ecto.UUID.generate()
        redirect_uri = "https://gateway.example/app/oauth/callback"

        flow = @upstream_code_flow

        attrs = %{
          authorization_type: "oauth_session",
          oauth_session_flow: flow,
          oauth_session_client_id: client_id,
          oauth_session_redirect_uri: redirect_uri
        }

        assert %{
                 "oauth_session_flow" => ^flow,
                 "oauth_session_client_id" => ^client_id,
                 "oauth_session_redirect_uri" => ^redirect_uri
               } = json_response(put(conn, path, upstream: attrs), 200)["data"]

        assert %{"oauth_session_redirect_uri" => ^redirect_uri} =
                 json_response(get(conn, Routes.admin_upstream_path(conn, :show, upstream)), 200)[
                   "data"
                 ]
      end
    end

    @tag authorized: ["upstreams:manage:all"]
    test "renders upstream when data is valid", %{
      conn: conn,
      upstream: %Upstream{id: id} = upstream
    } do
      conn =
        put(conn, Routes.admin_upstream_path(conn, :update, upstream), upstream: @update_attrs)

      assert %{"id" => ^id} = json_response(conn, 200)["data"]
    end

    @tag authorized: ["upstreams:manage:all"]
    test "renders errors when data is invalid", %{conn: conn, upstream: upstream} do
      conn =
        put(conn, Routes.admin_upstream_path(conn, :update, upstream), upstream: @invalid_attrs)

      assert json_response(conn, 422)["errors"] != %{}
    end
  end

  describe "delete upstream" do
    setup %{conn: conn} do
      upstream = fixture(:upstream)

      {:ok, conn: conn, upstream: upstream}
    end

    @tag authorized: ["upstreams:manage:all"]
    test "deletes chosen upstream", %{conn: conn, upstream: upstream} do
      conn = delete(conn, Routes.admin_upstream_path(conn, :delete, upstream))
      assert response(conn, 204)

      assert_error_sent(404, fn ->
        get(conn, Routes.admin_upstream_path(conn, :show, upstream))
      end)
    end
  end
end
