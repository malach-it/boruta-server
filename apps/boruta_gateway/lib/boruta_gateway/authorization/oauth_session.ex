defmodule BorutaGateway.Authorization.OauthSession do
  @behaviour BorutaGateway.Authorization
  @moduledoc false

  alias Plug.Conn.Cookies
  alias BorutaAuth.GatewaySession
  alias __MODULE__.CodeGrant
  alias BorutaGateway.Upstreams.Upstream
  @cookie "boruta_gateway_session"
  @access_cookie "boruta_gateway_access_token"
  @callback_path "/__implicit/callback"
  @callback_script_path @callback_path <> ".js"
  @hybrid_script_path "/__implicit/hybrid-callback.js"
  @hybrid_presentation_flows GatewaySession.hybrid_presentation_flows()
  @hybrid_flows GatewaySession.hybrid_flows()
  @code_flows GatewaySession.code_flows()

  defdelegate encode_session(session), to: BorutaAuth.GatewaySession, as: :encode
  defdelegate decode_session(value), to: BorutaAuth.GatewaySession, as: :decode

  def strip_cookie(header, upstream) do
    with issuer when is_binary(issuer) <- Boruta.Config.issuer(),
         %URI{scheme: scheme, host: host}
         when scheme in ["http", "https"] and is_binary(host) <- URI.parse(issuer),
         true <-
           Enum.any?([upstream.virtual_host, upstream.host], fn
             target when is_binary(target) -> String.downcase(target) == String.downcase(host)
             _ -> false
           end) do
      header
    else
      _ -> strip_cookie(header)
    end
  end

  def strip_cookie(header) do
    header
    |> String.split("\r\n")
    |> Enum.map_join("\r\n", &strip_cookie_line/1)
  end

  defp strip_cookie_line(line) do
    case String.split(line, ":", parts: 2) do
      [key, value] ->
        if String.downcase(key) == "cookie" do
          cookies =
            value |> String.split(";") |> Enum.reject(&gateway_cookie?/1) |> Enum.join(";")

          key <> ":" <> cookies
        else
          line
        end

      _ ->
        line
    end
  end

  defp gateway_cookie?(item) do
    Enum.any?([@cookie, @access_cookie], &String.starts_with?(String.trim(item), &1 <> "="))
  end

  def prepare(header, scheme, _body \\ "") do
    [line | _] = String.split(header, "\r\n")

    case String.split(line, " ") do
      ["GET", @callback_path, _] -> callback_page(header, scheme)
      [_, @callback_path, _] -> response(405, [{"Allow", "GET"}])
      ["GET", @callback_script_path, _] -> callback_script()
      [_, @callback_script_path, _] -> response(405, [{"Allow", "GET"}])
      ["GET", @hybrid_script_path, _] -> hybrid_callback_script()
      [_, @hybrid_script_path, _] -> response(405, [{"Allow", "GET"}])
      ["POST", "/__implicit/revoke", _] -> revoke(header, scheme)
      [_, "/__implicit/revoke", _] -> response(405, [{"Allow", "POST"}])
      _ -> :ok
    end
  end

  def authorize(
        header,
        method,
        %{authorize: true, authorization_type: type} = upstream,
        scheme
      )
      when type in ["oauth_session", "oauth_server_session"] do
    origin = origin(header, scheme)
    authorized_header = session_header(header, request_session(header), origin)

    result =
      if authorized_header != header && method not in ["GET", "HEAD", "OPTIONS"] &&
           get_header(header, "origin") != origin do
        revoke(header, scheme)
      else
        BorutaGateway.Authorization.OauthBearer.authorize(
          authorized_header,
          method,
          upstream,
          scheme
        )
      end

    case validate_session_client(result, authorized_header != header, upstream) do
      {:unauthorized, _, _, _} -> begin_login(header, method, upstream, origin, scheme)
      {:forbidden, _, _} -> begin_login(header, method, upstream, origin, scheme)
      result -> result
    end
  end

  def authorize(header, method, upstream, scheme) do
    BorutaGateway.Authorization.authorize(header, method, upstream, scheme)
  end

  defp session_header(header, %{token: token, origin: origin}, origin) do
    if get_header(header, "authorization"),
      do: header,
      else: header <> "\r\nAuthorization: Bearer " <> token
  end

  defp session_header(header, _session, _origin), do: header

  defp validate_session_client({:ok, token} = result, true, upstream) do
    if token.client.id == session_client_id(upstream),
      do: result,
      else: BorutaGateway.Authorization.Helpers.unauthorized(upstream, nil)
  end

  defp validate_session_client(result, _cookie_authorized?, _upstream), do: result

  defp session_client_id(%{
         oauth_session_flow: flow,
         oauth_session_client_id: id
       })
       when flow in @code_flows,
       do: id

  defp session_client_id(%{authorization_type: "oauth_server_session"}), do: nil
  defp session_client_id(_upstream), do: Boruta.ClientsAdapter.public!().id

  defp begin_login(header, method, upstream, origin, scheme, return_to \\ nil) do
    [_, request_target | _] = String.split(header, " ", parts: 3)
    target = return_to || request_target

    with true <- is_binary(origin) && local_target?(target),
         client_id when is_binary(client_id) <- session_client_id(upstream),
         {:ok, callback_uri, authorization_params, code_verifier} <-
           login_request(upstream, client_id, origin) do
      flow = upstream.oauth_session_flow

      state =
        if flow in ["authorization_code", "hybrid_code_id_token"],
          do: CodeGrant.new_state(),
          else: GatewaySession.new_state(flow)

      scopes =
        Map.get(upstream.required_scopes, method, []) ++
          Map.get(upstream.required_scopes, "*", [])

      scopes = if flow == "hybrid_code_id_token", do: Enum.uniq(["openid" | scopes]), else: scopes

      id =
        encode_session(%{
          state: state,
          target: target,
          origin: origin,
          client_id: client_id,
          presentation_client_id: authorization_params[:client_id],
          upstream_id: upstream.id,
          relying_party_redirect_uri: callback_uri,
          oauth_session_flow: flow,
          response_mode: if(flow in @hybrid_flows, do: "fragment"),
          oauth_session_wallet_uri: upstream.oauth_session_wallet_uri,
          code_verifier: code_verifier,
          nonce: authorization_params[:nonce],
          scope: Enum.join(scopes, " ")
        })

      query =
        authorization_params
        |> Map.put_new(:client_id, client_id)
        |> Map.merge(%{scope: Enum.join(scopes, " "), state: state})
        |> URI.encode_query()

      url =
        Boruta.Config.issuer()
        |> URI.parse()
        |> Map.put(:path, "/oauth/authorize")
        |> Map.put(:query, query)
        |> URI.to_string()

      response(302, [
        {"Location", url},
        {"Set-Cookie", session_cookie(id, scheme)},
        {"Set-Cookie",
         @access_cookie <>
           "=; Path=/; SameSite=Lax; Max-Age=0" <> if(scheme == "https", do: "; Secure", else: "")}
      ])
    else
      _ -> response(400, [])
    end
  end

  defp login_request(%{oauth_session_flow: flow} = upstream, client_id, origin)
       when flow in @code_flows do
    with redirect_uri when is_binary(redirect_uri) <- upstream.oauth_session_redirect_uri,
         %URI{path: path}
         when path not in [
                @callback_path,
                @callback_script_path,
                @hybrid_script_path,
                "/__implicit/revoke"
              ] <-
           URI.parse(redirect_uri),
         {:ok, params, verifier} <- CodeGrant.prepare(client_id, redirect_uri, origin, flow),
         {:ok, params} <- presentation_request(params, upstream, origin) do
      {:ok, redirect_uri, params, verifier}
    end
  end

  defp login_request(upstream, _client_id, origin) do
    callback_uri = origin <> @callback_path
    wallet_uri = upstream.oauth_session_wallet_uri

    case upstream.oauth_session_flow do
      "implicit" ->
        {:ok, callback_uri, %{response_type: "token", redirect_uri: callback_uri}, nil}

      "verifiable_presentation" ->
        {:ok, callback_uri,
         %{
           response_type: "vp_token",
           client_metadata: "{}",
           redirect_uri: wallet_uri || callback_uri
         }, nil}

      "wallet_initiated_presentation" ->
        wallet_uri =
          wallet_uri || Boruta.Config.issuer() <> "/accounts/wallet/verifiable-presentation"

        {:ok, callback_uri,
         %{response_type: "id_token vp_token", client_metadata: "{}", redirect_uri: wallet_uri},
         nil}

      _ ->
        :error
    end
  end

  defp presentation_request(params, %{oauth_session_flow: flow} = upstream, origin)
       when flow in @hybrid_presentation_flows do
    with %{id: client_id} <- Boruta.ClientsAdapter.public!(),
         {:ok, _callback_uri, presentation_params, nil} <-
           login_request(%{upstream | oauth_session_flow: presentation_flow(flow)}, nil, origin) do
      {:ok, Map.merge(presentation_params, %{client_id: client_id, nonce: params.nonce})}
    end
  end

  defp presentation_request(params, _upstream, _origin), do: {:ok, params}

  defp presentation_flow("wallet_initiated_hybrid_presentation"),
    do: "wallet_initiated_presentation"

  defp presentation_flow("verifier_initiated_hybrid_presentation"), do: "verifiable_presentation"

  def code_callback_request(header, method, upstream, scheme) do
    with [_, target, _] <- String.split(header, " ", parts: 3) do
      callback_path = URI.parse(upstream.oauth_session_redirect_uri || "").path

      case String.split(target, "?", parts: 2) do
        [^callback_path]
        when upstream.oauth_session_flow in @hybrid_flows and method == "GET" ->
          with {:ok, %{state: state, target: target} = session} <-
                 pending_code_session(header, upstream, scheme, callback_path),
               "code id_token" <- CodeGrant.callback_response_type(session) do
            render_hybrid_callback(state, target)
          else
            _ -> response(400, [{"Referrer-Policy", "no-referrer"}])
          end

        [path, query] ->
          params = URI.decode_query(query)

          if CodeGrant.state?(params["state"]) ||
               (path == callback_path && Map.has_key?(params, "code")),
             do: authorize_code_callback(header, method, upstream, scheme, path, params),
             else: :ordinary_request

        _ ->
          :ordinary_request
      end
    else
      _ -> :ordinary_request
    end
  end

  defp authorize_code_callback(header, method, upstream, scheme, path, params) do
    state = params["state"]

    with {:ok, %{state: ^state, target: target, code_verifier: verifier} = session} <-
           pending_code_session(header, upstream, scheme, path),
         :ok <- authorize_callback_method(method, session),
         true <- CodeGrant.state?(state),
         false <- Map.has_key?(params, "error"),
         false <- Map.has_key?(params, "id_token"),
         code when is_binary(code) and code != "" <- params["code"],
         :ok <- CodeGrant.validate_callback(code, session) do
      {:ok, {:oauth_code_callback, target, verifier, session[:nonce]}}
    else
      {:method_not_allowed, expected_method} ->
        response(405, [{"Allow", expected_method}, {"Referrer-Policy", "no-referrer"}])

      _ ->
        response(400, [{"Referrer-Policy", "no-referrer"}])
    end
  end

  defp authorize_callback_method(method, session) do
    expected_method =
      if CodeGrant.callback_response_type(session) == "code id_token", do: "POST", else: "GET"

    if method == expected_method, do: :ok, else: {:method_not_allowed, expected_method}
  end

  defp pending_code_session(header, upstream, scheme, path) do
    origin = origin(header, scheme)
    client_id = upstream.oauth_session_client_id
    upstream_id = upstream.id
    redirect_uri = upstream.oauth_session_redirect_uri
    flow = upstream.oauth_session_flow

    with true <-
           upstream.authorize && Upstream.authorization_type(upstream) == "oauth_server_session",
         true <- flow in @code_flows,
         true <- is_binary(redirect_uri) && is_binary(client_id),
         true <- is_binary(origin),
         %{
           oauth_session_flow: ^flow,
           origin: ^origin,
           target: target,
           upstream_id: ^upstream_id,
           client_id: ^client_id,
           relying_party_redirect_uri: ^redirect_uri
         } = session <- decode_session(cookie(header)),
         %URI{path: ^path} <- URI.parse(redirect_uri),
         true <- local_target?(target) do
      {:ok, session}
    else
      _ -> :error
    end
  end

  defp local_target?(target) do
    Regex.match?(~r/\A\/[^\x00-\x20\x7f\\]*\z/, target) and
      not String.starts_with?(target, "//")
  end

  defp callback_page(header, scheme) do
    current_origin = origin(header, scheme)

    case decode_session(cookie(header)) do
      %{state: state, target: target, origin: ^current_origin} ->
        render_callback(state, target, scheme)

      _ ->
        restart_login(header, scheme, current_origin, nil)
    end
  end

  defp render_callback(state, target, scheme) do
    render_callback_page(
      %{state: state, target: target, secure: scheme == "https"},
      @callback_script_path
    )
  end

  defp render_hybrid_callback(state, target) do
    render_callback_page(%{state: state, target: target}, @hybrid_script_path)
  end

  defp render_callback_page(context, script_path) do
    nonce = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

    context =
      context
      |> Jason.encode!()
      |> Plug.HTML.html_escape()

    body = """
    <!doctype html><meta charset="utf-8"><title>Signing in</title>
    <meta name="boruta-callback" content="#{context}">
    <p id="boruta-callback-status" role="status">Signing in…</p>
    <a id="boruta-callback-retry" hidden>Start sign-in again</a>
    <script nonce="#{nonce}" src="#{script_path}" defer></script>
    """

    {:browser_response,
     "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n" <>
       "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n" <>
       "Content-Security-Policy: default-src 'none'; script-src 'nonce-#{nonce}'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'\r\n" <>
       "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body}
  end

  defp hybrid_callback_script do
    javascript_response("""
    const context = JSON.parse(document.querySelector('meta[name="boruta-callback"]').content);
    const params = new URLSearchParams(location.hash.slice(1));
    const code = params.get('code');
    const state = params.get('state');
    const idToken = params.get('id_token');
    history.replaceState(null, '', location.pathname);

    if (state !== context.state || !code || !idToken || params.has('error')) {
      document.getElementById('boruta-callback-status').textContent = 'The hybrid sign-in response is invalid.';
      const retry = document.getElementById('boruta-callback-retry');
      retry.href = context.target;
      retry.hidden = false;
    } else {
      const form = document.createElement('form');
      form.method = 'POST';
      form.action = '?' + new URLSearchParams({code, state}).toString();
      const token = document.createElement('input');
      token.type = 'hidden';
      token.name = 'id_token';
      token.value = idToken;
      form.append(token);
      document.body.append(form);
      form.submit();
    }
    """)
  end

  defp callback_script do
    javascript_response("""
    const context = JSON.parse(document.querySelector('meta[name="boruta-callback"]').content);
    const params = new URLSearchParams(location.hash.slice(1));
    history.replaceState(null, '', location.pathname);
    const target = new URL(context.target, location.origin);
    const status = document.getElementById('boruta-callback-status');
    const retry = document.getElementById('boruta-callback-retry');
    const token = params.get('access_token');

    function complete() {
      if (target.origin !== location.origin) return 'The requested page is invalid.';
      retry.href = target.href;
      if (params.get('state') !== context.state) return 'This sign-in no longer matches the current gateway session.';
      if (!token || !/^[\\x21-\\x7e]+$/.test(token)) return 'The sign-in response is missing a valid access token.';

      const value = btoa(token).replace(/\\+/g, '-').replace(/\\//g, '_').replace(/=+$/, '');
      const expires = Number(params.get('expires_in'));
      const age = Number.isFinite(expires) && expires > 0 ? Math.min(3600, Math.floor(expires)) : 3600;
      const accessCookie = '#{@access_cookie}=' + value;
      const cookie = accessCookie + '; Path=/; SameSite=Lax; Max-Age=' + age + (context.secure ? '; Secure' : '');
      if (cookie.length > 4096) return 'The gateway session cookie is too large.';

      document.cookie = cookie;
      if (!document.cookie.split(';').some(entry => entry.trim() === accessCookie)) {
        return 'The browser did not save the gateway session cookie.';
      }

      const idToken = params.get('id_token');
      if (idToken) target.hash = new URLSearchParams({id_token: idToken}).toString();
      location.replace(target.href);
    }

    const message = complete();
    if (message) {
      status.textContent = message;
      retry.hidden = !retry.hasAttribute('href');
    }
    """)
  end

  defp javascript_response(body) do
    {:browser_response,
     "HTTP/1.1 200 OK\r\nContent-Type: text/javascript; charset=utf-8\r\n" <>
       "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n" <>
       "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body}
  end

  defp request_session(header) do
    context = decode_session(cookie(header))
    cookies = (get_header(header, "cookie") || "") |> Cookies.decode()

    with %{} <- context,
         value when is_binary(value) <- cookies[@access_cookie],
         {:ok, token} <- Base.url_decode64(value, padding: false),
         true <- String.valid?(token) && Regex.match?(~r/\A[\x21-\x7e]+\z/, token) do
      Map.put(context, :token, token)
    else
      _ -> context
    end
  end

  defp revoke(header, scheme) do
    current_origin = origin(header, scheme)
    session = request_session(header)

    if current_origin && get_header(header, "origin") == current_origin do
      result = revoke_session_token(session, current_origin)

      case result do
        :ok ->
          restart_login(header, scheme, current_origin, session)

        :error ->
          response(500, [])
      end
    else
      restart_login(header, scheme, current_origin, session)
    end
  end

  defp revoke_session_token(%{token: value, origin: origin} = session, origin) do
    case Boruta.AccessTokensAdapter.get_by(value: value) do
      nil -> :ok
      token -> revoke_session_token_for_client(token, session)
    end
  end

  defp revoke_session_token(_session, _origin), do: :ok

  defp revoke_session_token_for_client(token, session) do
    client_id =
      case session do
        %{oauth_session_flow: flow, client_id: id} when flow in @code_flows -> id
        _ -> Boruta.ClientsAdapter.public!().id
      end

    case token.client.id == client_id &&
           Boruta.AccessTokensAdapter.revoke(token) do
      {:ok, _} -> :ok
      false -> :ok
      _ -> :error
    end
  end

  defp restart_login(header, scheme, current_origin, session) do
    context =
      case session do
        %{origin: ^current_origin} -> session
        _ -> %{}
      end

    scopes = Boruta.Oauth.Scope.split(context[:scope] || "")

    upstream = %BorutaGateway.Upstreams.Upstream{
      id: context[:upstream_id],
      required_scopes: %{"GET" => scopes},
      oauth_session_flow: context[:oauth_session_flow] || "verifiable_presentation",
      oauth_session_wallet_uri: context[:oauth_session_wallet_uri],
      oauth_session_client_id: context[:client_id],
      oauth_session_redirect_uri: context[:relying_party_redirect_uri]
    }

    begin_login(header, "GET", upstream, current_origin, scheme, context[:target] || "/")
  end

  defp cookie(header) do
    (get_header(header, "cookie") || "") |> Cookies.decode() |> Map.get(@cookie)
  end

  defp origin(header, scheme) do
    host = get_header(header, "host")
    if host && Regex.match?(~r/\A[a-zA-Z0-9.\[\]:-]+\z/, host), do: scheme <> "://" <> host
  end

  defp get_header(header, name) do
    header
    |> String.split("\r\n")
    |> Enum.find_value(fn line ->
      case String.split(line, ":", parts: 2) do
        [key, value] -> if String.downcase(key) == name, do: String.trim(value)
        _ -> nil
      end
    end)
  end

  defp session_cookie(id, scheme) do
    @cookie <>
      "=" <>
      id <>
      "; Path=/; HttpOnly; SameSite=Lax; Max-Age=3600" <>
      if(scheme == "https", do: "; Secure", else: "")
  end

  defp response(status, headers) do
    if Enum.any?(headers, fn {key, value} -> key == "Set-Cookie" && byte_size(value) > 4096 end) do
      build_response(400, [])
    else
      build_response(status, headers)
    end
  end

  defp build_response(status, headers) do
    reason =
      %{
        204 => "No Content",
        302 => "Found",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        405 => "Method Not Allowed",
        500 => "Internal Server Error"
      }[status]

    headers = Enum.map_join(headers, "", fn {key, value} -> key <> ": " <> value <> "\r\n" end)

    {:browser_response,
     "HTTP/1.1 #{status} #{reason}\r\n" <>
       headers <>
       "Cache-Control: no-store\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"}
  end
end
