defmodule BorutaGateway.BrowserSessionTest do
  use ExUnit.Case, async: false
  use BorutaGateway.DataCase
  alias BorutaGateway.Authorization.OauthSession, as: BrowserSession

  setup do
    previous = Application.get_env(:boruta_gateway, :session_secret_key_base)
    Application.put_env(:boruta_gateway, :session_secret_key_base, String.duplicate("s", 64))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:boruta_gateway, :session_secret_key_base, previous),
        else: Application.delete_env(:boruta_gateway, :session_secret_key_base)
    end)

    :ok
  end

  test "session cookies are encrypted and reject tampering" do
    session = %{token: "private-token", origin: "https://example.com"}
    value = BrowserSession.encode_session(session)
    refute value =~ "private-token"
    assert BrowserSession.decode_session(value) == session
    assert BrowserSession.decode_session(value <> "corrupted") == nil
    assert BrowserSession.decode_session(nil) == nil
  end

  test "callback rejects POST requests" do
    id =
      BrowserSession.encode_session(%{
        state: "expected",
        origin: "https://example.com",
        target: "/private"
      })

    header =
      "POST /__implicit/callback HTTP/1.1\r\nHost: example.com\r\nCookie: boruta_gateway_session=#{id}\r\n\r\n"

    assert {:browser_response, response} =
             BrowserSession.prepare(header, "https", "access_token=bad&state=wrong")

    assert response =~ "405 Method Not Allowed"
    assert %{state: "expected"} = BrowserSession.decode_session(id)
  end

  test "ordinary requests pass through callback handling" do
    assert :ok = BrowserSession.prepare("GET /private HTTP/1.1\r\nHost: example.com\r\n", "https")
  end

  for pkce <- [true, false] do
    @pkce pkce
    test "forwards a bound authorization code to the upstream with PKCE set to #{pkce}" do
      alias Boruta.Oauth
      alias BorutaGateway.Authorization
      alias BorutaGateway.Upstreams.Upstream

      redirect_uri = "https://example.com/private/oauth/callback"

      {:ok, client} =
        Boruta.Ecto.Admin.create_client(%{
          redirect_uris: [redirect_uri],
          supported_grant_types: ["authorization_code"],
          confidential: not @pkce,
          pkce: @pkce
        })

      upstream = %Upstream{
        id: Ecto.UUID.generate(),
        authorize: true,
        authorization_type: "oauth_session",
        oauth_session_flow: "authorization_code",
        oauth_session_client_id: client.id,
        oauth_session_redirect_uri: redirect_uri
      }

      target = "/private?view=full"
      request = "GET #{target} HTTP/1.1\r\nHost: example.com\r\n"

      assert {:browser_response, login} =
               Authorization.authorize(request, "GET", upstream, "https")

      [_, location] = Regex.run(~r/Location: ([^\r\n]+)/, login)
      [_, cookie] = Regex.run(~r/boruta_gateway_session=([^;]+)/, login)
      params = URI.decode_query(URI.parse(location).query)

      assert %{"response_type" => "code", "redirect_uri" => ^redirect_uri, "state" => state} =
               params

      %{code_verifier: verifier} = BrowserSession.decode_session(cookie)

      if @pkce do
        assert params["code_challenge_method"] == "S256"

        assert params["code_challenge"] ==
                 Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)

        refute location =~ verifier
      else
        assert verifier == nil
        refute Map.has_key?(params, "code_challenge")
      end

      assert {:ok, %{code: code}} =
               Oauth.Authorization.token(%Oauth.CodeRequest{
                 client_id: client.id,
                 redirect_uri: redirect_uri,
                 state: state,
                 resource_owner: %Oauth.ResourceOwner{sub: "did:key:gateway-test"},
                 code_challenge: params["code_challenge"],
                 code_challenge_method: params["code_challenge_method"]
               })

      callback = fn path, state ->
        query = URI.encode_query(%{code: code.value, state: state})

        "GET #{path}?#{query} HTTP/1.1\r\nHost: example.com\r\nCookie: boruta_gateway_session=#{cookie}\r\n"
      end

      for invalid <- [
            callback.("/private/oauth/callback", "gateway-code.wrong"),
            callback.("/private", state)
          ] do
        assert {:browser_response, "HTTP/1.1 400" <> _} =
                 Authorization.authorize(invalid, "GET", upstream, "https")
      end

      valid = callback.("/private/oauth/callback", state)

      assert {:browser_response, "HTTP/1.1 400" <> _} =
               Authorization.authorize(
                 valid,
                 "GET",
                 %{upstream | id: Ecto.UUID.generate()},
                 "https"
               )

      assert {:ok, {:oauth_code_callback, ^target, ^verifier, nil}} =
               Authorization.authorize(valid, "GET", upstream, "https")

      # The upstream can still redeem the code after the gateway authorizes forwarding.
      assert {:ok, %{token: access_token}} =
               Oauth.Authorization.token(%Oauth.AuthorizationCodeRequest{
                 client_id: client.id,
                 redirect_uri: redirect_uri,
                 code: code.value,
                 code_verifier: verifier || "",
                 client_authentication: %{type: "basic", value: client.secret}
               })

      assert {:browser_response, "HTTP/1.1 400" <> _} =
               Authorization.authorize(valid, "GET", upstream, "https")

      assert {:ok, authorized} =
               Authorization.authorize(
                 request <> "Authorization: Bearer #{access_token.value}\r\n",
                 "GET",
                 upstream,
                 "https"
               )

      assert authorized.value == access_token.value

      encoded = Base.url_encode64(access_token.value, padding: false)

      session_request =
        request <>
          "Cookie: boruta_gateway_session=#{cookie}; boruta_gateway_access_token=#{encoded}\r\n"

      assert {:ok, authorized} =
               Authorization.authorize(session_request, "GET", upstream, "https")

      assert authorized.value == access_token.value
    end
  end

  for {flow, response_type} <- [
        {"verifier_initiated_hybrid_presentation", "vp_token"},
        {"wallet_initiated_hybrid_presentation", "id_token vp_token"}
      ] do
    @hybrid_presentation_flow flow
    @presentation_response_type response_type
    test "#{flow} initiates presentation with a separate code exchange client" do
      alias Boruta.Ecto.{Admin, ClientStore}
      alias BorutaAuth.GatewaySession
      alias BorutaGateway.Authorization
      alias BorutaGateway.Upstreams.Upstream

      previous = ClientStore.get_public()
      {:ok, presentation_client} = Admin.create_client(%{})
      ClientStore.put_public(Boruta.ClientsAdapter.get_client(presentation_client.id))

      on_exit(fn ->
        case previous do
          {:ok, client} -> ClientStore.put_public(client)
          _ -> ClientStore.invalidate_public()
        end
      end)

      redirect_uri = "https://example.com/private/callback"

      {:ok, exchange_client} =
        Admin.create_client(%{
          redirect_uris: [redirect_uri],
          supported_grant_types: ["authorization_code"],
          pkce: true
        })

      upstream = %Upstream{
        id: Ecto.UUID.generate(),
        authorize: true,
        authorization_type: "oauth_server_session",
        oauth_session_flow: @hybrid_presentation_flow,
        oauth_session_client_id: exchange_client.id,
        oauth_session_redirect_uri: redirect_uri,
        required_scopes: %{"GET" => ["employee"]}
      }

      header = "GET /private?view=full HTTP/1.1\r\nHost: example.com\r\n"

      assert {:browser_response, "HTTP/1.1 302" <> _ = login} =
               Authorization.authorize(header, "GET", upstream, "https")

      [_, location] = Regex.run(~r/Location: ([^\r\n]+)/, login)
      [_, cookie] = Regex.run(~r/boruta_gateway_session=([^;]+)/, login)
      params = URI.decode_query(URI.parse(location).query)
      assert params["client_id"] == presentation_client.id
      assert params["response_type"] == @presentation_response_type
      assert params["scope"] == "employee"
      refute Map.has_key?(params, "code_challenge")
      assert GatewaySession.hybrid_presentation_state?(params["state"], @hybrid_presentation_flow)

      session = BrowserSession.decode_session(cookie)
      assert session.client_id == exchange_client.id
      assert session.presentation_client_id == presentation_client.id
      assert session.relying_party_redirect_uri == redirect_uri
      assert session.response_mode == "fragment"
      assert session.nonce == params["nonce"]
      assert is_binary(session.code_verifier)

      verifier = session.code_verifier
      nonce = session.nonce

      assert {:ok, code} =
               Boruta.CodesAdapter.create(%{
                 client: Boruta.ClientsAdapter.get_client(exchange_client.id),
                 redirect_uri: redirect_uri,
                 state: session.state,
                 nonce: nonce,
                 scope: "employee",
                 response_type: "code id_token",
                 code_challenge:
                   Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false),
                 code_challenge_method: "S256",
                 sub: Ecto.UUID.generate(),
                 authorization_details: []
               })

      query = URI.encode_query(%{code: code.value, state: session.state})

      bridge =
        "GET /private/callback HTTP/1.1\r\nHost: example.com\r\nCookie: boruta_gateway_session=#{cookie}\r\n"

      assert {:browser_response, "HTTP/1.1 200" <> page} =
               Authorization.authorize(bridge, "GET", upstream, "https")

      assert page =~ ~s(src="/__implicit/hybrid-callback.js")

      callback =
        "/private/callback?#{query} HTTP/1.1\r\nHost: example.com\r\nCookie: boruta_gateway_session=#{cookie}\r\n"

      assert {:browser_response, "HTTP/1.1 405" <> _} =
               Authorization.authorize("GET " <> callback, "GET", upstream, "https")

      assert {:ok, {:oauth_code_callback, "/private?view=full", ^verifier, ^nonce}} =
               Authorization.authorize("POST " <> callback, "POST", upstream, "https")
    end
  end

  test "unprotected endpoints do not initiate login" do
    assert {:ok, nil} =
             BorutaGateway.Authorization.authorize(
               "GET / HTTP/1.1\r\nAccept: text/html\r\n",
               "GET",
               %BorutaGateway.Upstreams.Upstream{authorize: false},
               "https"
             )
  end

  for {flow, wallet_uri} <- [
        {"implicit", nil},
        {"implicit", "https://wallet.example.com/authorize"},
        {"verifiable_presentation", nil},
        {"verifiable_presentation", "https://wallet.example.com/authorize"},
        {"wallet_initiated_presentation", nil},
        {"wallet_initiated_presentation", "https://wallet.example.com/authorize"}
      ] do
    @flow flow
    @wallet_uri wallet_uri
    test "#{flow} browser login with wallet #{inspect(wallet_uri)} preserves its flow, query parameters and secure session cookie" do
      alias Boruta.Ecto.{Admin, ClientStore}
      previous = ClientStore.get_public()
      {:ok, client} = Admin.create_client(%{access_token_ttl: 3600})
      ClientStore.put_public(Boruta.ClientsAdapter.get_client(client.id))

      on_exit(fn ->
        case previous do
          {:ok, client} -> ClientStore.put_public(client)
          _ -> ClientStore.invalidate_public()
        end
      end)

      upstream = %BorutaGateway.Upstreams.Upstream{
        authorize: true,
        authorization_type: "oauth_session",
        oauth_session_flow: @flow,
        oauth_session_wallet_uri: @wallet_uri,
        required_scopes: %{}
      }

      header = "GET /private?view=full HTTP/1.1\r\nHost: example.com\r\nAccept: text/html\r\n\r\n"

      assert {:browser_response, response} =
               BorutaGateway.Authorization.authorize(header, "GET", upstream, "https")

      assert response =~ "302 Found"

      response_type =
        case @flow do
          "implicit" -> "token"
          "verifiable_presentation" -> "vp_token"
          "wallet_initiated_presentation" -> "id_token vp_token"
        end

      assert response =~ URI.encode_query(%{response_type: response_type})
      assert response =~ "client_metadata=" == (@flow != "implicit")
      assert response =~ "; Secure"
      [_, id] = Regex.run(~r/boruta_gateway_session=([^;]+)/, response)

      assert %{target: "/private?view=full", state: state} =
               BrowserSession.decode_session(id)

      assert BrowserSession.decode_session(id).oauth_session_flow == @flow
      assert BrowserSession.decode_session(id).oauth_session_wallet_uri == @wallet_uri

      assert BrowserSession.decode_session(id).relying_party_redirect_uri ==
               "https://example.com/__implicit/callback"

      assert BrowserSession.decode_session(id).client_id == client.id

      [_, location] = Regex.run(~r/Location: ([^\r\n]+)/, response)
      query = location |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      refute Map.has_key?(query, "relying_party_session")
      refute Map.has_key?(query, "relying_party_redirect_uri")
      refute location =~ id

      assert response =~ "state=" <> state

      redirect_uri =
        case @flow do
          "implicit" ->
            "https://example.com/__implicit/callback"

          "verifiable_presentation" ->
            @wallet_uri || "https://example.com/__implicit/callback"

          "wallet_initiated_presentation" ->
            @wallet_uri || Boruta.Config.issuer() <> "/accounts/wallet/verifiable-presentation"
        end

      assert response =~ URI.encode_query(%{redirect_uri: redirect_uri})
      public = Boruta.ClientsAdapter.get_client(client.id)

      {:ok, token} =
        Boruta.AccessTokensAdapter.create(%{client: public, scope: "", sub: "user"}, [])

      callback_header =
        "GET /__implicit/callback HTTP/1.1\r\nHost: example.com\r\nCookie: boruta_gateway_session=#{id}\r\n\r\n"

      assert {:browser_response, page} = BrowserSession.prepare(callback_header, "https")

      [_, nonce] =
        Regex.run(
          ~r/<script nonce="([^"]+)" src="\/__implicit\/callback\.js" defer><\/script>/,
          page
        )

      assert page =~ "script-src 'nonce-#{nonce}'"
      context = %{state: state, target: "/private?view=full", secure: true}
      assert page =~ Plug.HTML.html_escape(Jason.encode!(context))

      assert {:browser_response, script_response} =
               BrowserSession.prepare(
                 "GET /__implicit/callback.js HTTP/1.1\r\nHost: example.com\r\n\r\n",
                 "https"
               )

      [headers, script] = String.split(script_response, "\r\n\r\n", parts: 2)
      assert headers =~ "Content-Type: text/javascript; charset=utf-8"
      fragment = URI.encode_query(%{access_token: token.value, state: state, expires_in: 600})
      result = run_callback(script, context, fragment)
      assert result["redirect"] == "https://example.com/private?view=full"
      assert result["cookie"] =~ "Max-Age=600"
      assert result["cookie"] =~ "; Secure"
      refute result["cookie"] =~ "HttpOnly"

      if @flow != "implicit" do
        id_token = "signed.presentation.token"

        result =
          run_callback(
            script,
            context,
            fragment <> "&" <> URI.encode_query(%{id_token: id_token})
          )

        assert result["cleared"]
        assert result["redirect"] == "https://example.com/private?view=full#id_token=#{id_token}"
        refute result["cookie"] =~ id_token
      end

      invalid =
        run_callback(
          script,
          context,
          URI.encode_query(%{
            access_token: token.value,
            state: "wrong",
            id_token: "signed.presentation.token"
          })
        )

      refute invalid["cookie"]
      refute invalid["redirect"]
      assert invalid["message"] =~ "no longer matches"
      assert invalid["retry"] == "https://example.com/private?view=full"

      blocked = run_callback(script, context, fragment, cookies_allowed: false)
      refute blocked["redirect"]
      assert blocked["message"] =~ "did not save"

      access_cookie = result["cookie"] |> String.split(";") |> hd()
      session = id <> "; " <> access_cookie

      request =
        "GET /private HTTP/1.1\r\nHost: example.com\r\nCookie: boruta_gateway_session=#{session}\r\n\r\n"

      assert {:ok, authorized} =
               BorutaGateway.Authorization.authorize(request, "GET", upstream, "https")

      assert authorized.value == token.value

      revoke_header =
        "POST /__implicit/revoke HTTP/1.1\r\nHost: example.com\r\nOrigin: https://example.com\r\nCookie: boruta_gateway_session=#{session}\r\n\r\n"

      assert {:browser_response, revoked} = BrowserSession.prepare(revoke_header, "https")
      assert revoked =~ "302 Found"
      assert revoked =~ URI.encode_query(%{response_type: response_type})
      assert revoked =~ URI.encode_query(%{redirect_uri: redirect_uri})
      [_, pending] = Regex.run(~r/boruta_gateway_session=([^;]+)/, revoked)
      assert %{target: "/private?view=full", state: _} = BrowserSession.decode_session(pending)
      assert BrowserSession.decode_session(pending).oauth_session_flow == @flow
      assert BrowserSession.decode_session(pending).oauth_session_wallet_uri == @wallet_uri
      refute Map.has_key?(BrowserSession.decode_session(pending), :token)
      assert revoked =~ "; Secure"
      assert {:browser_response, repeated} = BrowserSession.prepare(revoke_header, "https")
      assert repeated =~ "302 Found"

      assert {:browser_response, redirect} =
               BorutaGateway.Authorization.authorize(request, "GET", upstream, "https")

      assert redirect =~ URI.encode_query(%{response_type: response_type})
    end
  end

  test "revocation restarts login when the origin or cookie is missing" do
    alias Boruta.Ecto.{Admin, ClientStore}
    previous = ClientStore.get_public()
    {:ok, client} = Admin.create_client(%{access_token_ttl: 3600})
    ClientStore.put_public(Boruta.ClientsAdapter.get_client(client.id))

    on_exit(fn ->
      case previous do
        {:ok, client} -> ClientStore.put_public(client)
        _ -> ClientStore.invalidate_public()
      end
    end)

    header = "POST /__implicit/revoke HTTP/1.1\r\nHost: example.com\r\n"
    assert {:browser_response, denied} = BrowserSession.prepare(header, "https")
    assert denied =~ "302 Found"
    assert denied =~ "response_type=vp_token"

    assert {:browser_response, empty} =
             BrowserSession.prepare(header <> "Origin: https://example.com\r\n", "https")

    assert empty =~ "302 Found"
    assert empty =~ "response_type=vp_token"

    assert {:browser_response, method} =
             BrowserSession.prepare(
               "GET /__implicit/revoke HTTP/1.1\r\nHost: example.com\r\n",
               "https"
             )

    assert method =~ "405 Method Not Allowed"
    assert method =~ "Allow: POST"
  end

  test "expired and foreign-key cookies are rejected" do
    expired =
      Plug.Crypto.encrypt(
        String.duplicate("s", 64),
        "boruta gateway browser session v1",
        %{token: "expired"},
        signed_at: System.system_time(:second) - 3601
      )

    assert BrowserSession.decode_session(expired) == nil

    foreign =
      Plug.Crypto.encrypt(String.duplicate("x", 64), "boruta gateway browser session v1", %{
        token: "foreign"
      })

    assert BrowserSession.decode_session(foreign) == nil
  end

  test "forwarding removes only the gateway session cookie" do
    header = "GET / HTTP/1.1\r\nCookie: app=one; boruta_gateway_session=secret; other=two\r\n\r\n"
    result = BrowserSession.strip_cookie(header)
    refute result =~ "secret"
    assert result =~ "app=one"
    assert result =~ "other=two"
  end

  defp run_callback(script, context, fragment, opts \\ []) do
    runner = """
    const vm = require('node:vm');
    const output = {};
    const status = {set textContent(text) {output.message = text;}};
    const retry = {set href(url) {output.retry = url;}, hasAttribute() {return Boolean(output.retry);}};
    const document = {
      querySelector() {return {content: process.argv[2]};},
      getElementById(id) {return id === 'boruta-callback-status' ? status : retry;},
      set cookie(value) {if (process.argv[4] === 'true') output.cookie = value;},
      get cookie() {return output.cookie?.split(';')[0] || '';}
    };
    vm.runInNewContext(process.argv[1], {
      URL, URLSearchParams, btoa,
      document,
      history: {replaceState() {output.cleared = true;}},
      location: {hash: '#' + process.argv[3], pathname: '/__implicit/callback', origin: 'https://example.com', replace(value) {output.redirect = value;}}
    });
    process.stdout.write(JSON.stringify(output));
    """

    cookies_allowed = opts |> Keyword.get(:cookies_allowed, true) |> to_string()

    {output, 0} =
      System.cmd("node", ["-e", runner, script, Jason.encode!(context), fragment, cookies_allowed])

    Jason.decode!(output)
  end
end
