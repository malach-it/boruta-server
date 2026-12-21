defmodule BorutaWeb.PresentationAuthorizationTest do
  use BorutaWeb.ConnCase
  import BorutaWeb.Factory
  alias Boruta.Oauth
  alias Boruta.Oauth.Authorization.AccessToken
  alias BorutaWeb.Oauth.AuthorizeController
  alias BorutaWeb.PresentationAuthorization, as: Presentation

  setup %{conn: conn} = tags do
    previous = Application.get_env(:boruta_gateway, :session_secret_key_base)
    Application.put_env(:boruta_gateway, :session_secret_key_base, String.duplicate("g", 64))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:boruta_gateway, :session_secret_key_base, previous),
        else: Application.delete_env(:boruta_gateway, :session_secret_key_base)
    end)

    wallet_uri = "https://wallet.example/authorize"
    relying_party_uri = "https://gateway.example/__implicit/callback"
    scope = if tags[:private_scope], do: insert(:scope, public: false).name, else: ""

    client =
      insert(:client, redirect_uris: [relying_party_uri, wallet_uri], authorize_scope: false)

    redirect_uri = if tags[:wallet], do: wallet_uri, else: relying_party_uri

    code =
      insert(:token,
        client: client,
        type: "code",
        response_type: "vp_token token",
        sub: "did:key:presenter",
        scope: scope,
        state: "gateway-state",
        redirect_uri: redirect_uri
      )

    token = Boruta.CodesAdapter.get_by(value: code.value)
    conn = %{conn | secret_key_base: String.duplicate("p", 64), query_params: %{}}
    response = %{client: token.client, code: token, redirect_uri: code.redirect_uri}
    bound = Presentation.bind(conn, response)
    cookie = bound.resp_cookies[Presentation.cookie_name(code.value)]
    browser = Plug.Test.put_req_cookie(conn, Presentation.cookie_name(code.value), cookie.value)
    %{conn: conn, browser: browser, cookie: cookie, code: code, response: response}
  end

  @tag :wallet
  test "recovers the relying party callback from the encrypted gateway cookie", ctx do
    conn = Plug.Test.put_req_cookie(ctx.conn, "boruta_gateway_session", gateway_session(ctx))
    {browser, params} = presentation_context(conn, ctx)
    assert params["redirect_uri"] == "https://gateway.example/__implicit/callback"
    assert ctx.code.redirect_uri == "https://wallet.example/authorize"
    refute Map.has_key?(params, "relying_party_session")

    # Subsequent SSE requests only need the issuer's presentation cookie.
    refute Map.has_key?(fetch_cookies(browser).cookies, "boruta_gateway_session")
    assert {:ok, url} = Presentation.complete(ctx.conn, ctx.code.value, params)
    uri = URI.parse(url)
    assert uri.host == "gateway.example"
    assert uri.path == "/__implicit/callback"
    fragment = URI.decode_query(uri.fragment)
    assert fragment["state"] == ctx.code.state

    assert {:ok, token} =
             AccessToken.authorize(value: fragment["access_token"])

    assert token.client.id == ctx.code.client_id
    assert token.sub == ctx.code.sub
    assert {:error, _} = Presentation.complete(ctx.conn, ctx.code.value, params)
  end

  @tag :wallet
  test "ignores query session values and uses the wallet redirect when the cookie is absent",
       ctx do
    conn = %{
      ctx.conn
      | query_params: %{
          "relying_party_session" => gateway_session(ctx),
          "relying_party_redirect_uri" => "https://attacker.example/callback"
        }
    }

    {_browser, params} = presentation_context(conn, ctx)
    assert params["redirect_uri"] == ctx.code.redirect_uri
    refute Map.has_key?(params, "relying_party_session")
    refute Map.has_key?(params, "relying_party_redirect_uri")
    assert {:ok, url} = Presentation.complete(ctx.conn, ctx.code.value, params)
    assert URI.parse(url).host == "wallet.example"
  end

  @tag :wallet
  test "query parameters cannot override a valid gateway cookie", ctx do
    conn = %{
      ctx.conn
      | query_params: %{
          "relying_party_session" => gateway_session(ctx, %{state: "wrong"}),
          "redirect_uri" => "https://attacker.example/callback"
        }
    }

    conn = Plug.Test.put_req_cookie(conn, "boruta_gateway_session", gateway_session(ctx))
    {_browser, params} = presentation_context(conn, ctx)
    assert params["redirect_uri"] == "https://gateway.example/__implicit/callback"
  end

  @tag :wallet
  test "an unregistered redirect in an authentic cookie cannot receive an access token", ctx do
    value =
      gateway_session(ctx, %{relying_party_redirect_uri: "https://unregistered.example/callback"})

    conn = Plug.Test.put_req_cookie(ctx.conn, "boruta_gateway_session", value)
    {_browser, params} = presentation_context(conn, ctx)
    assert params["redirect_uri"] == "https://unregistered.example/callback"
    assert {:error, _} = Presentation.complete(ctx.conn, ctx.code.value, params)
    assert BorutaAuth.Repo.get!(Boruta.Ecto.Token, ctx.code.id).revoked_at
  end

  @tag :wallet
  test "an authentic cookie can select another registered redirect independently of its origin",
       ctx do
    value = gateway_session(ctx, %{relying_party_redirect_uri: ctx.code.redirect_uri})
    conn = Plug.Test.put_req_cookie(ctx.conn, "boruta_gateway_session", value)
    {_browser, params} = presentation_context(conn, ctx)
    assert params["redirect_uri"] == "https://wallet.example/authorize"
    assert {:ok, url} = Presentation.complete(ctx.conn, ctx.code.value, params)
    assert URI.parse(url).host == "wallet.example"
  end

  @tag :wallet
  test "rejects tampered and mismatched relying party sessions", ctx do
    expired =
      Plug.Crypto.encrypt(
        String.duplicate("g", 64),
        "boruta gateway browser session v1",
        BorutaAuth.GatewaySession.decode(gateway_session(ctx)),
        signed_at: System.system_time(:second) - 3601
      )

    for value <- [
          expired,
          gateway_session(ctx) <> "bad",
          gateway_session(ctx, %{state: "other-state"}),
          gateway_session(ctx, %{client_id: "other-client"}),
          gateway_session(ctx, %{oauth_session_flow: "implicit"}),
          gateway_session(ctx, %{relying_party_redirect_uri: nil}),
          gateway_session(ctx, %{origin: nil}),
          BorutaAuth.GatewaySession.encode(%{}),
          BorutaAuth.GatewaySession.encode("not a session"),
          Plug.Crypto.encrypt(String.duplicate("x", 64), "boruta gateway browser session v1", %{})
        ] do
      conn = Plug.Test.put_req_cookie(ctx.conn, "boruta_gateway_session", value)
      bound = Presentation.bind(conn, ctx.response)
      refute Map.has_key?(bound.resp_cookies, Presentation.cookie_name(ctx.code.value))
      assert :error = Presentation.context(ctx.conn, ctx.code.value)

      assert response(
               AuthorizeController.authenticated?(ctx.conn, %{
                 "code" => ctx.code.value
               }),
               401
             )

      refute BorutaAuth.Repo.get!(Boruta.Ecto.Token, ctx.code.id).revoked_at
    end
  end

  defp presentation_context(conn, ctx) do
    bound = Presentation.bind(conn, ctx.response)
    name = Presentation.cookie_name(ctx.code.value)
    browser = Plug.Test.put_req_cookie(ctx.conn, name, bound.resp_cookies[name].value)
    assert {:ok, params} = Presentation.context(browser, ctx.code.value)
    {browser, params}
  end

  defp gateway_session(ctx, overrides \\ %{}) do
    %{
      state: ctx.code.state,
      client_id: ctx.code.client_id,
      origin: "https://gateway.example",
      relying_party_redirect_uri: "https://gateway.example/__implicit/callback",
      oauth_session_flow: "verifiable_presentation"
    }
    |> Map.merge(overrides)
    |> BorutaAuth.GatewaySession.encode()
  end

  @tag :cookie_cleanup
  test "binding deletes previous presentation cookies and keeps unrelated cookies", ctx do
    old_name = Presentation.cookie_name("previous-code")

    conn =
      ctx.conn
      |> Plug.Test.put_req_cookie(old_name, "previous")
      |> Plug.Test.put_req_cookie("unrelated", "keep")
      |> Presentation.bind(ctx.response)

    assert conn.resp_cookies[old_name].max_age == 0
    assert conn.resp_cookies[old_name].path == "/"
    refute Map.has_key?(conn.resp_cookies, "unrelated")
    current = conn.resp_cookies[Presentation.cookie_name(ctx.code.value)]
    assert current.max_age == 300
    assert current.path == "/"
    assert current.http_only
  end

  test "cookie is encrypted, HttpOnly and bound to the presentation code", ctx do
    assert ctx.cookie.http_only
    assert ctx.cookie.secure
    assert ctx.cookie.same_site == "Lax"
    refute ctx.cookie.value =~ ctx.code.value
    assert {:ok, params} = Presentation.context(ctx.browser, ctx.code.value)
    assert params["state"] == "gateway-state"
    assert params["response_type"] == "token"
    assert params["redirect_uri"] == ctx.code.redirect_uri
    assert :error = Presentation.context(ctx.conn, ctx.code.value)

    tampered =
      Plug.Test.put_req_cookie(
        ctx.conn,
        Presentation.cookie_name(ctx.code.value),
        ctx.cookie.value <> "bad"
      )

    assert :error = Presentation.context(tampered, ctx.code.value)
  end

  test "completion returns the implicit callback with the verified subject and is single-use",
       ctx do
    assert {:ok, params} = Presentation.context(ctx.browser, ctx.code.value)
    assert {:ok, url} = Presentation.complete(ctx.conn, ctx.code.value, params)
    uri = URI.parse(url)
    assert uri.host == "gateway.example"
    assert uri.path == "/__implicit/callback"
    fragment = URI.decode_query(uri.fragment)
    assert fragment["state"] == "gateway-state"
    assert fragment["token_type"] == "bearer"

    assert {:ok, token} =
             AccessToken.authorize(value: fragment["access_token"])

    assert token.sub == "did:key:presenter"
    assert token.client.id == ctx.code.client_id
    assert {:error, _} = Presentation.complete(ctx.conn, ctx.code.value, params)
  end

  @tag :private_scope
  test "a verified presentation grants private scopes without granting them to ordinary implicit requests",
       ctx do
    assert {:ok, params} = Presentation.context(ctx.browser, ctx.code.value)

    assert {:ok, request} =
             Oauth.Request.authorize_request(
               %{ctx.conn | query_params: params},
               ctx.response.code.resource_owner
             )

    assert {:error, %Oauth.Error{error: :invalid_scope}} =
             Oauth.Authorization.preauthorize(request)

    assert {:ok, url} = Presentation.complete(ctx.conn, ctx.code.value, params)
    fragment = url |> URI.parse() |> Map.fetch!(:fragment) |> URI.decode_query()
    assert {:ok, token} = AccessToken.authorize(value: fragment["access_token"])
    assert token.scope == ctx.code.scope
    assert token.sub == ctx.code.sub
    assert token.client.id == ctx.code.client_id
    assert token.previous_code == ctx.code.value
    assert {:error, _} = Presentation.complete(ctx.conn, ctx.code.value, params)

    assert {:error, %Oauth.Error{error: :invalid_scope}} =
             Oauth.Authorization.preauthorize(request)
  end

  @tag :private_scope
  test "completion cannot add scopes to the verified presentation", ctx do
    extra_scope = insert(:scope, public: false)
    assert {:ok, params} = Presentation.context(ctx.browser, ctx.code.value)
    params = Map.put(params, "scope", ctx.code.scope <> " " <> extra_scope.name)
    assert {:error, _} = Presentation.complete(ctx.conn, ctx.code.value, params)
    assert BorutaAuth.Repo.get!(Boruta.Ecto.Token, ctx.code.id).revoked_at
  end

  @tag :private_scope
  test "private scope completion still requires the implicit grant", ctx do
    client = BorutaAuth.Repo.get!(Boruta.Ecto.Client, ctx.code.client_id)

    client
    |> Ecto.Changeset.change(supported_grant_types: ["vp_token"])
    |> BorutaAuth.Repo.update!()

    Boruta.Ecto.Clients.invalidate(client)
    assert {:ok, params} = Presentation.context(ctx.browser, ctx.code.value)
    assert {:error, _} = Presentation.complete(ctx.conn, ctx.code.value, params)
  end

  test "failed token issuance leaves the presentation code revoked", ctx do
    {:ok, params} = Presentation.context(ctx.browser, ctx.code.value)
    params = Map.put(params, "redirect_uri", "https://unregistered.example/callback")
    assert {:error, _} = Presentation.complete(ctx.conn, ctx.code.value, params)
    assert BorutaAuth.Repo.get!(Boruta.Ecto.Token, ctx.code.id).revoked_at

    assert {:error, _} =
             Presentation.complete(
               ctx.conn,
               ctx.code.value,
               Map.put(params, "redirect_uri", ctx.code.redirect_uri)
             )
  end

  test "concurrent completion issues only one access token", ctx do
    {:ok, params} = Presentation.context(ctx.browser, ctx.code.value)
    params = Map.put(params, "redirect_uri", ctx.code.redirect_uri)
    owner = self()

    results =
      1..2
      |> Enum.map(fn _ ->
        Task.async(fn ->
          Ecto.Adapters.SQL.Sandbox.allow(BorutaAuth.Repo, owner, self())
          Presentation.complete(ctx.conn, ctx.code.value, params)
        end)
      end)
      |> Enum.map(&Task.await/1)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &match?({:error, _}, &1)) == 1
  end

  test "SSE respects the machine user's same-device response mode", ctx do
    code = insert(:token, type: "code", response_type: "id_token vp_token")
    machine = %{metadata: %{"response_mode" => %{"value" => "direct_post"}}}
    send(self(), {:authenticated, "https://issuer.example/oauth/authorize", machine})
    on_exit(fn -> BorutaWeb.PresentationServer.cancel_presentation(code.value) end)

    conn = AuthorizeController.authenticated?(ctx.conn, %{"code" => code.value})

    assert response(conn, 200) ==
             "event: message\ndata: wallet requested a same device authorization\n\n"
  end

  test "SSE sends the ID token in the implicit callback fragment", ctx do
    id_token = "signed.presentation.token"

    send(
      self(),
      {:authenticated, "https://issuer.example/oauth/authorize?code=intermediate", id_token}
    )

    conn =
      AuthorizeController.authenticated?(ctx.browser, %{"code" => ctx.code.value})

    assert ["event: authenticated", "data: " <> url] =
             conn |> response(200) |> String.split("\n", trim: true)

    uri = URI.parse(url)
    assert uri.host == "gateway.example"
    assert uri.path == "/__implicit/callback"
    assert uri.query == nil

    assert %{
             "access_token" => access_token,
             "id_token" => ^id_token,
             "state" => "gateway-state",
             "token_type" => "bearer"
           } = URI.decode_query(uri.fragment)

    assert {:ok, _token} = AccessToken.authorize(value: access_token)

    BorutaWeb.PresentationServer.cancel_presentation(ctx.code.value)
  end

  @tag :wallet
  @tag :private_scope
  test "wallet completion requires the linked presentation and keeps the original gateway callback",
       ctx do
    state = BorutaAuth.GatewaySession.new_state("wallet_initiated_presentation")
    client = BorutaAuth.Repo.get!(Boruta.Ecto.Client, ctx.code.client_id)

    initial =
      insert(:token,
        client: client,
        type: "code",
        response_type: "id_token vp_token",
        id_token: "wallet-id-token",
        state: state,
        sub: ctx.code.sub,
        redirect_uri: ctx.code.redirect_uri
      )

    response = %{ctx.response | code: Boruta.CodesAdapter.get_by(value: initial.value)}

    gateway_cookie =
      gateway_session(ctx, %{
        state: state,
        scope: ctx.code.scope,
        oauth_session_flow: "wallet_initiated_presentation"
      })

    bound =
      ctx.conn
      |> Plug.Test.put_req_cookie("boruta_gateway_session", gateway_cookie)
      |> Presentation.bind_wallet_initiated(response)

    cookie_name = Presentation.cookie_name(initial.value)

    browser =
      Plug.Test.put_req_cookie(ctx.conn, cookie_name, bound.resp_cookies[cookie_name].value)

    assert {:ok, params} = Presentation.context(browser, initial.value)
    assert :error = Presentation.context(ctx.conn, initial.value)
    assert params["scope"] == ctx.code.scope

    attrs = [
      client: client,
      type: "code",
      response_type: "vp_token",
      previous_code: initial.value,
      state: state,
      sub: ctx.code.sub,
      redirect_uri: ctx.code.redirect_uri,
      scope: ctx.code.scope
    ]

    insufficient = insert(:token, Keyword.put(attrs, :scope, ""))
    other_holder = insert(:token, Keyword.put(attrs, :sub, "did:key:other"))
    unlinked = insert(:token, Keyword.delete(attrs, :previous_code))

    for rejected <- [insufficient, other_holder, unlinked] do
      assert {:error, :invalid_presentation} =
               Presentation.complete_wallet(
                 ctx.conn,
                 initial.value,
                 rejected.value,
                 params,
                 "signed-id-token"
               )
    end

    presentation = insert(:token, attrs)
    id_token = "signed.presentation.token"
    send(self(), {:wallet_completed, presentation.value, id_token})

    conn = AuthorizeController.authenticated?(browser, %{"code" => initial.value})

    assert ["event: authenticated", "data: " <> url] =
             conn |> response(200) |> String.split("\n", trim: true)

    uri = URI.parse(url)
    assert uri.host == "gateway.example"
    assert uri.path == "/__implicit/callback"

    assert %{"id_token" => ^id_token, "state" => ^state, "access_token" => access_token} =
             URI.decode_query(uri.fragment)

    assert {:ok, token} = AccessToken.authorize(value: access_token)
    assert token.scope == ctx.code.scope
    assert token.previous_code == presentation.value

    assert {:error, :invalid_presentation} =
             Presentation.complete_wallet(
               ctx.conn,
               initial.value,
               presentation.value,
               params,
               id_token
             )

    BorutaWeb.PresentationServer.cancel_presentation(initial.value)
  end

  test "expired and code-mismatched cookies are rejected", ctx do
    params = %{code: ctx.code.value, params: %{}}

    expired =
      Plug.Crypto.encrypt(
        ctx.conn.secret_key_base,
        "presentation implicit authorization v1",
        params,
        signed_at: System.system_time(:second) - 301
      )

    expired_conn =
      Plug.Test.put_req_cookie(ctx.conn, Presentation.cookie_name(ctx.code.value), expired)

    assert :error = Presentation.context(expired_conn, ctx.code.value)

    other =
      Plug.Test.put_req_cookie(ctx.conn, Presentation.cookie_name("other"), ctx.cookie.value)

    assert :error = Presentation.context(other, "other")
  end

  for {flow, mode} <- [
        {"verifier_initiated_hybrid_presentation", "fragment"},
        {"wallet_initiated_hybrid_presentation", "fragment"},
        {"wallet_initiated_hybrid_presentation", nil}
      ] do
    @hybrid_flow flow
    @response_mode mode
    @tag :private_scope
    test "#{flow} with response mode #{inspect(mode)} returns credential claims bound to a redeemable OAuth code",
         ctx do
      flow = @hybrid_flow
      wallet? = flow == "wallet_initiated_hybrid_presentation"
      state = BorutaAuth.GatewaySession.new_state(flow)
      redirect_uri = "https://gateway.example/app/callback"
      conn = %{ctx.conn | secret_key_base: BorutaWeb.Endpoint.config(:secret_key_base)}

      {:ok, client} =
        Boruta.Ecto.Admin.create_client(%{
          redirect_uris: [redirect_uri],
          supported_grant_types: ["authorization_code"],
          confidential: wallet?,
          pkce: not wallet?
        })

      presenter = BorutaAuth.Repo.get!(Boruta.Ecto.Client, ctx.code.client_id)

      initial_attrs = [
        client: presenter,
        type: "code",
        state: state,
        sub: ctx.code.sub,
        redirect_uri: ctx.code.redirect_uri,
        scope: ctx.code.scope
      ]

      initial =
        if wallet? do
          insert(
            :token,
            initial_attrs ++ [response_type: "id_token vp_token", id_token: "wallet-id-token"]
          )
        end

      presentation =
        insert(
          :token,
          initial_attrs ++ [response_type: "vp_token", previous_code: initial && initial.value]
        )

      response = %{
        ctx.response
        | code: Boruta.CodesAdapter.get_by(value: (initial || presentation).value)
      }

      code = Boruta.CodesAdapter.get_by(value: presentation.value)
      verifier = if wallet?, do: nil, else: String.duplicate("v", 43)
      nonce = "gateway-nonce"

      session =
        gateway_session(ctx, %{
          client_id: client.id,
          presentation_client_id: presenter.id,
          state: state,
          scope: code.scope,
          relying_party_redirect_uri: redirect_uri,
          oauth_session_flow: flow,
          response_mode: @response_mode,
          code_verifier: verifier,
          nonce: nonce
        })

      initiation = Plug.Test.put_req_cookie(conn, "boruta_gateway_session", session)

      bound =
        if wallet?,
          do: Presentation.bind_wallet_initiated(initiation, response),
          else: Presentation.bind(initiation, response)

      cookie = Presentation.cookie_name(response.code.value)
      browser = Plug.Test.put_req_cookie(conn, cookie, bound.resp_cookies[cookie].value)
      assert {:ok, params} = Presentation.context(browser, response.code.value)
      credentials = [%{"department" => "Engineering"}]
      assert {:ok, id_token} = Oauth.IdToken.sign_presentation(code, credentials)

      result =
        if wallet? do
          Presentation.complete_wallet(conn, initial.value, code.value, params, id_token)
        else
          Presentation.complete(conn, code.value, params, id_token)
        end

      assert {:ok, url} = result
      assert %URI{path: "/app/callback", query: query, fragment: fragment} = URI.parse(url)
      oauth_client = Boruta.ClientsAdapter.get_client(client.id)
      audience = oauth_client.id
      sub = code.sub
      key = JOSE.JWK.from_pem(oauth_client.public_key)

      value =
        if @response_mode == "fragment" do
          assert query == nil

          assert %{"state" => ^state, "code" => value, "id_token" => jwt} =
                   URI.decode_query(fragment)

          refute Map.has_key?(URI.decode_query(fragment), "access_token")
          hash = Oauth.Client.Crypto.hash(value, oauth_client)

          assert {true,
                  %JOSE.JWT{
                    fields: %{
                      "aud" => ^audience,
                      "sub" => ^sub,
                      "nonce" => ^nonce,
                      "c_hash" => ^hash,
                      "presented_credentials" => ^credentials
                    }
                  }, _} =
                   JOSE.JWT.verify_strict(key, [oauth_client.id_token_signature_alg], jwt)

          value
        else
          assert fragment == nil
          assert %{"state" => ^state, "code" => value} = URI.decode_query(query)
          refute Map.has_key?(URI.decode_query(query), "id_token")
          value
        end

      exchange = %{
        "grant_type" => "authorization_code",
        "client_id" => client.id,
        "redirect_uri" => redirect_uri,
        "code" => value
      }

      {request, exchange} =
        if wallet? do
          basic_auth = Base.encode64("#{client.id}:#{client.secret}")
          {put_req_header(build_conn(), "authorization", "Basic #{basic_auth}"), exchange}
        else
          {build_conn(), Map.put(exchange, "code_verifier", verifier)}
        end

      assert %{"access_token" => token_value, "id_token" => jwt} =
               request |> post("/oauth/token", exchange) |> json_response(200)

      assert {:ok, access_token} = AccessToken.authorize(value: token_value)

      assert MapSet.new(Oauth.Scope.split(access_token.scope)) ==
               MapSet.new(["openid", code.scope])

      hash = Oauth.Client.Crypto.hash(token_value, oauth_client)

      assert {true,
              %JOSE.JWT{
                fields: %{
                  "aud" => ^audience,
                  "sub" => ^sub,
                  "nonce" => ^nonce,
                  "at_hash" => ^hash,
                  "presented_credentials" => ^credentials
                }
              }, _} =
               JOSE.JWT.verify_strict(key, [oauth_client.id_token_signature_alg], jwt)

      assert %{"error" => "invalid_grant"} =
               request |> post("/oauth/token", exchange) |> json_response(400)
    end
  end

  test "credential offers do not set the presentation cookie", ctx do
    response = Map.update!(ctx.response, :code, &%{&1 | response_type: "pre-authorized_code"})
    assert Presentation.bind(ctx.conn, response).resp_cookies == %{}
  end
end
