defmodule BorutaWeb.PresentationAuthorization do
  @moduledoc false
  import Plug.Conn
  alias Boruta.Oauth
  alias BorutaAuth.GatewaySession
  @salt "presentation implicit authorization v1"

  def bind(conn, response) do
    with true <- implicit?(response.code),
         false <- GatewaySession.wallet_presentation_state?(response.code.state),
         {:ok, redirect_uri} <- relying_party_redirect_uri(conn, response) do
      bind_context(conn, response, redirect_uri, response.code.scope)
    else
      _ -> conn
    end
  end

  def bind_wallet_initiated(conn, response) do
    conn = fetch_cookies(conn)

    with %{response_type: "id_token vp_token", state: state} <- response.code,
         true <- GatewaySession.wallet_presentation_state?(state),
         %{
           state: ^state,
           client_id: client_id,
           relying_party_redirect_uri: redirect_uri,
           oauth_session_flow: "wallet_initiated_presentation",
           scope: scope
         }
         when is_binary(redirect_uri) and is_binary(scope) <-
           GatewaySession.decode(conn.cookies["boruta_gateway_session"]),
         true <- client_id == response.client.id do
      bind_context(conn, response, redirect_uri, scope)
    else
      _ -> conn
    end
  end

  defp bind_context(conn, response, redirect_uri, scope) do
    params =
      conn.query_params
      |> Map.take(["resource"])
      |> Map.merge(%{
        "client_id" => response.client.id,
        "redirect_uri" => redirect_uri,
        "scope" => scope,
        "state" => response.code.state,
        "response_type" => "token"
      })

    code = response.code.value

    value =
      Plug.Crypto.encrypt(conn.secret_key_base, @salt, %{code: code, params: params},
        max_age: 300
      )

    conn
    |> clear_other_cookies(cookie_name(code))
    |> put_resp_cookie(cookie_name(code), value,
      http_only: true,
      secure: true,
      same_site: "Lax",
      max_age: 300,
      path: "/"
    )
  end

  defp relying_party_redirect_uri(conn, response) do
    conn = fetch_cookies(conn)

    value = conn.cookies["boruta_gateway_session"]

    case value do
      nil ->
        {:ok, response.code.redirect_uri}

      value ->
        case GatewaySession.decode(value) do
          %{
            state: state,
            client_id: client_id,
            origin: origin,
            relying_party_redirect_uri: redirect_uri,
            oauth_session_flow: "verifiable_presentation"
          }
          when is_binary(origin) and is_binary(redirect_uri) ->
            if state == response.code.state && client_id == response.client.id do
              {:ok, redirect_uri}
            else
              :error
            end

          _ ->
            :error
        end
    end
  end

  defp clear_other_cookies(conn, current_name) do
    conn = fetch_cookies(conn)
    names = Map.keys(conn.req_cookies) ++ Map.keys(conn.resp_cookies)

    names
    |> Enum.uniq()
    |> Enum.reduce(conn, fn name, conn ->
      if name != current_name && String.starts_with?(name, "boruta_presentation_") do
        delete_resp_cookie(conn, name, path: "/", http_only: true, secure: true, same_site: "Lax")
      else
        conn
      end
    end)
  end

  def context(conn, code) do
    conn = fetch_cookies(conn)
    value = conn.cookies[cookie_name(code)]

    case value && Plug.Crypto.decrypt(conn.secret_key_base, @salt, value, max_age: 300) do
      {:ok, %{code: ^code, params: params}} ->
        {:ok, params}

      nil ->
        case Boruta.CodesAdapter.get_by(value: code) do
          %{} = token ->
            if implicit?(token) || GatewaySession.wallet_presentation_state?(token.state),
              do: :error,
              else: {:ok, nil}

          _ ->
            {:ok, nil}
        end

      _ ->
        :error
    end
  end

  def complete(conn, code, params, id_token \\ nil) do
    complete_once(code, fn -> complete_locked(conn, code, params, id_token) end)
  end

  def complete_wallet(conn, initial_code, presentation_code, params, id_token)
      when is_binary(id_token) do
    complete_once(initial_code, fn ->
      state = params["state"]
      client_id = params["client_id"]

      with true <- GatewaySession.wallet_presentation_state?(state),
           %Oauth.Token{
             response_type: "id_token vp_token",
             state: ^state,
             client: %{id: ^client_id},
             sub: sub,
             id_token: wallet_id_token
           } = initial
           when is_binary(wallet_id_token) <-
             Boruta.CodesAdapter.get_by(value: initial_code),
           %Oauth.Token{
             response_type: "vp_token",
             previous_code: ^initial_code,
             state: ^state,
             client: %{id: ^client_id},
             sub: ^sub,
             scope: scope
           } = presentation <- Boruta.CodesAdapter.get_by(value: presentation_code),
           :ok <- Oauth.Token.ensure_valid(initial),
           :ok <- Oauth.Token.ensure_valid(presentation),
           true <-
             MapSet.new(Oauth.Scope.split(scope)) ==
               MapSet.new(Oauth.Scope.split(params["scope"])),
           {:ok, _revoked} <- Boruta.CodesAdapter.revoke(initial) do
        complete_locked(conn, presentation_code, Map.put(params, "scope", scope), id_token)
      else
        _ -> {:error, :invalid_presentation}
      end
    end)
  end

  def complete_wallet(_conn, _initial_code, _presentation_code, _params, _id_token),
    do: {:error, :invalid_presentation}

  defp complete_once(code, callback) do
    # Serialize completion across connected gateway and issuer nodes.
    case :global.trans({{__MODULE__, code}, self()}, callback) do
      :aborted -> {:error, :invalid_presentation}
      result -> result
    end
  end

  defp complete_locked(conn, code, params, id_token) do
    with %Oauth.Token{} = token <- Boruta.CodesAdapter.get_by(value: code),
         :ok <- Oauth.Token.ensure_valid(token),
         true <- implicit?(token) && token.client.id == params["client_id"],
         %Oauth.ResourceOwner{} = owner <- token.resource_owner,
         true <- owner.sub == token.sub,
         {:ok, _revoked} <- Boruta.CodesAdapter.revoke(token) do
      issue_token(conn, token, owner, params, id_token)
    else
      _ -> {:error, :invalid_presentation}
    end
  end

  defp issue_token(conn, code, owner, params, id_token) do
    # The verified code grants these private scopes. Re-running ordinary implicit
    # scope authorization would discard that proof, while granting scopes on the
    # public client would also authorize callers without a presentation.
    with true <- params["scope"] == code.scope,
         {:ok, %Oauth.TokenRequest{} = request} <-
           Oauth.Request.authorize_request(%{conn | query_params: params}, owner),
         true <- request.response_types == ["token"],
         {:ok, client} <-
           Oauth.Authorization.Client.authorize(
             id: request.client_id,
             source: nil,
             redirect_uri: request.redirect_uri,
             grant_type: request.grant_type
           ),
         {:ok, owner} <- Oauth.Authorization.ResourceOwner.authorize(resource_owner: owner),
         :ok <- Oauth.Authorization.Nonce.authorize(request),
         {:ok, resource} <-
           Oauth.Authorization.Resource.authorize(request.resource, client, code.resource),
         {:ok, access_token} <-
           Boruta.AccessTokensAdapter.create(
             %{
               client: client,
               redirect_uri: request.redirect_uri,
               sub: owner.sub,
               resource_owner: owner,
               scope: code.scope,
               resource: resource,
               state: code.state,
               previous_code: code.value
             },
             refresh_token: false
           ) do
      response = Oauth.AuthorizeResponse.from_tokens(%{token: access_token}, request)
      authorize_success(conn, %{response | id_token: id_token})
    else
      _ -> {:error, :invalid_authorization}
    end
  end

  def authorize_success(_conn, response),
    do: {:ok, Oauth.AuthorizeResponse.redirect_to_url(response)}

  def authorize_error(_conn, _error), do: {:error, :invalid_authorization}
  def resource_owner_error(_conn, _error), do: {:error, :invalid_resource_owner}

  def cookie_name(code),
    do: "boruta_presentation_" <> Base.url_encode64(:crypto.hash(:sha256, code), padding: false)

  defp implicit?(code) do
    types = String.split(code.response_type || "")
    List.first(types) == "vp_token"
  end
end
