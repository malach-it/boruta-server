defmodule BorutaWeb.PresentationAuthorization.Hybrid do
  @moduledoc false

  alias Boruta.Oauth
  alias Boruta.Oauth.Client
  alias BorutaAuth.GatewaySession

  @claims_salt "presentation claims for authorization code exchange v1"
  @claims_prefix "boruta-presentation-v1."
  @presentation_flows GatewaySession.hybrid_presentation_flows()

  def issue(secret_key_base, presentation, owner, params, hybrid, jwt) do
    with true <- params["scope"] == presentation.scope,
         {:ok, credentials} <- presented_credentials(presentation, jwt),
         %Client{} = client <- Boruta.ClientsAdapter.get_client(hybrid.client_id),
         false <- Client.public?(client),
         true <- Client.grant_type_supported?(client, "authorization_code"),
         true <- client.pkce == is_binary(hybrid.verifier),
         :ok <- Client.check_redirect_uri(client, params["redirect_uri"]),
         {:ok, resource} <-
           Oauth.Authorization.Resource.authorize(
             params["resource"],
             client,
             presentation.resource
           ),
         proof <-
           seal_claims(
             secret_key_base,
             presentation.state,
             owner.sub,
             hybrid,
             client,
             credentials
           ),
         {:ok, code} <- create_code(presentation, owner, params, hybrid, client, resource, proof) do
      authorize_response(code, credentials)
    else
      _ -> {:error, :invalid_authorization}
    end
  end

  def exchange_claims(
        secret_key_base,
        %Oauth.TokenResponse{
          token: %Oauth.Token{
            type: "access_token",
            previous_code: code_value,
            client: %{id: client_id} = client,
            sub: sub
          },
          id_token: id_token
        } = response
      )
      when is_binary(code_value) do
    with %Oauth.Token{
           type: "code",
           response_type: response_type,
           state: state,
           id_token: @claims_prefix <> proof
         } = code <-
           Boruta.CodesAdapter.get_by(value: code_value),
         true <- response_type in ["code", "code id_token"],
         true <-
           Enum.any?(@presentation_flows, &GatewaySession.hybrid_presentation_state?(state, &1)) do
      nonce = code.nonce

      with true <- code.client.id == client_id && code.sub == sub,
           {:ok, credentials} <- open_claims(secret_key_base, code, proof),
           true <- is_binary(id_token),
           {:ok, %{"aud" => ^client_id, "sub" => ^sub, "nonce" => ^nonce} = claims} <-
             Joken.peek_claims(id_token),
           jwt when is_binary(jwt) <-
             Client.Crypto.id_token_sign(
               Map.put(claims, "presented_credentials", credentials),
               client
             ) do
        {:ok, %{response | id_token: jwt}}
      else
        _ -> {:error, :invalid_presentation_claims}
      end
    else
      _ -> {:ok, response}
    end
  end

  def exchange_claims(_secret_key_base, response), do: {:ok, response}

  defp seal_claims(secret_key_base, state, sub, hybrid, client, credentials) do
    claims = %{
      state: state,
      sub: sub,
      nonce: hybrid.nonce,
      client_id: client.id,
      credentials: credentials
    }

    @claims_prefix <>
      Plug.Crypto.encrypt(secret_key_base, @claims_salt, claims,
        max_age: client.authorization_code_ttl
      )
  end

  defp open_claims(
         secret_key_base,
         %{state: state, sub: sub, nonce: nonce, client: %{id: client_id}},
         proof
       ) do
    with {:ok,
          %{
            state: ^state,
            sub: ^sub,
            nonce: ^nonce,
            client_id: ^client_id,
            credentials: [_ | _] = credentials
          }} <-
           Plug.Crypto.decrypt(secret_key_base, @claims_salt, proof) do
      {:ok, credentials}
    else
      _ -> :error
    end
  end

  defp presented_credentials(%{client: client, sub: sub}, jwt) when is_binary(jwt) do
    algorithm = client.id_token_signature_alg

    with {:ok, %{"alg" => ^algorithm}} <- Joken.peek_header(jwt),
         {:ok, key} <- signing_key(client, algorithm),
         {true, %JOSE.JWT{fields: claims}, _} <- JOSE.JWT.verify_strict(key, [algorithm], jwt),
         %{
           "iss" => issuer,
           "aud" => audience,
           "sub" => ^sub,
           "exp" => expiry,
           "presented_credentials" => [_ | _] = credentials
         } <- claims,
         true <- issuer == issuer(client) && audience == client.id,
         true <- is_integer(expiry) && expiry > System.os_time(:second) do
      {:ok, credentials}
    else
      _ -> :error
    end
  end

  defp presented_credentials(_presentation, _jwt), do: :error

  defp signing_key(%{secret: secret}, "HS" <> _) when is_binary(secret),
    do: {:ok, JOSE.JWK.from_oct(secret)}

  defp signing_key(%{public_key: pem}, algorithm)
       when is_binary(pem) and
              algorithm in ["RS256", "RS384", "RS512", "ES256", "ES384", "ES512", "EdDSA"] do
    case JOSE.JWK.from_pem(pem) do
      %JOSE.JWK{} = key -> {:ok, key}
      _ -> :error
    end
  end

  defp signing_key(_client, _algorithm), do: :error

  defp create_code(presentation, owner, params, hybrid, client, resource, proof) do
    verifier = hybrid.verifier
    challenge = verifier && Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)
    scope = ["openid" | Oauth.Scope.split(presentation.scope)] |> Enum.uniq() |> Enum.join(" ")

    Boruta.CodesAdapter.create(%{
      client: client,
      resource_owner: owner,
      sub: owner.sub,
      redirect_uri: params["redirect_uri"],
      resource: resource,
      scope: scope,
      state: presentation.state,
      nonce: hybrid.nonce,
      response_type: if(hybrid[:response_mode] == "fragment", do: "code id_token", else: "code"),
      id_token: proof,
      code_challenge: challenge,
      code_challenge_method: challenge && "S256",
      authorization_details: presentation.authorization_details
    })
  end

  defp authorize_response(%{response_type: "code id_token", client: client} = code, credentials) do
    issued_at = DateTime.to_unix(code.inserted_at)

    claims = %{
      "iss" => issuer(client),
      "aud" => client.id,
      "sub" => code.sub,
      "iat" => issued_at,
      "auth_time" => issued_at,
      "exp" => issued_at + client.id_token_ttl,
      "nonce" => code.nonce,
      "c_hash" => Client.Crypto.hash(code.value, client),
      "presented_credentials" => credentials
    }

    case Client.Crypto.id_token_sign(claims, client) do
      jwt when is_binary(jwt) ->
        response =
          Oauth.AuthorizeResponse.from_tokens(%{code: code, id_token: %{value: jwt}}, %{
            response_mode: "fragment"
          })

        {:ok, %{response | expires_in: nil}}

      {:error, _reason} ->
        Boruta.CodesAdapter.revoke(code)
        {:error, :invalid_authorization}
    end
  end

  defp authorize_response(code, _credentials) do
    response = Oauth.AuthorizeResponse.from_tokens(%{code: code}, %{})
    {:ok, %{response | expires_in: nil}}
  end

  defp issuer(client), do: Boruta.Did.controller(client.did) || Boruta.Config.issuer()
end
