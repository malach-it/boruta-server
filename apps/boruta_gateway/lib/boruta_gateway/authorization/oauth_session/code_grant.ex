defmodule BorutaGateway.Authorization.OauthSession.CodeGrant do
  @moduledoc false

  alias Boruta.Oauth
  alias Boruta.Oauth.Client
  alias BorutaAuth.GatewaySession

  @state_prefix "gateway-code."
  @hybrid_flows GatewaySession.hybrid_flows()

  def new_state, do: @state_prefix <> random_value()

  def state?(@state_prefix <> _), do: true
  def state?(_), do: false

  def response_type(flow) when flow in @hybrid_flows, do: "code id_token"
  def response_type("authorization_code"), do: "code"

  def callback_response_type(%{response_mode: "fragment"}), do: "code id_token"
  def callback_response_type(%{oauth_session_flow: "hybrid_code_id_token"}), do: "code id_token"
  def callback_response_type(_session), do: "code"

  def prepare(client_id, redirect_uri, origin, flow) do
    with true <- same_origin?(redirect_uri, origin),
         %Client{} = client <- client(client_id),
         :ok <- Client.check_redirect_uri(client, redirect_uri) do
      {pkce_params, verifier} = pkce_parameters(client)

      params =
        Map.merge(pkce_params, %{response_type: response_type(flow), redirect_uri: redirect_uri})

      params =
        if flow in @hybrid_flows, do: Map.put(params, :nonce, random_value()), else: params

      params =
        if flow == "hybrid_code_id_token",
          do: Map.put(params, :response_mode, "fragment"),
          else: params

      {:ok, params, verifier}
    end
  end

  def validate_callback(
        value,
        %{
          state: state,
          client_id: client_id,
          relying_party_redirect_uri: redirect_uri,
          code_verifier: verifier,
          scope: scope,
          oauth_session_flow: flow
        } = session
      ) do
    expected_type = callback_response_type(session)

    with %Client{} = client <- client(client_id),
         true <- client.pkce == is_binary(verifier),
         {:ok,
          %Oauth.Token{
            state: ^state,
            redirect_uri: ^redirect_uri,
            response_type: ^expected_type,
            nonce: nonce,
            scope: granted_scope
          }} <-
           Oauth.Authorization.Code.authorize(%{
             value: value,
             client: client,
             redirect_uri: redirect_uri,
             code_verifier: verifier
           }),
         true <- flow == "authorization_code" || (is_binary(nonce) && nonce == session[:nonce]),
         true <- Oauth.Scope.split(scope) -- Oauth.Scope.split(granted_scope) == [] do
      :ok
    else
      _ -> :error
    end
  end

  defp client(id) when is_binary(id) do
    with %Client{} = client <- Boruta.ClientsAdapter.get_client(id),
         true <- Client.grant_type_supported?(client, "authorization_code"),
         true <- client.pkce || Client.should_check_secret?(client, "authorization_code") do
      client
    end
  end

  defp client(_), do: :error

  defp pkce_parameters(%Client{pkce: false}), do: {%{}, nil}

  defp pkce_parameters(%Client{pkce: true}) do
    verifier = random_value()
    challenge = :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false)
    {%{code_challenge: challenge, code_challenge_method: "S256"}, verifier}
  end

  defp random_value, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  defp same_origin?(redirect_uri, origin) do
    with {:ok, %URI{scheme: scheme, host: host, port: port}} <- URI.new(origin),
         {:ok,
          %URI{
            scheme: ^scheme,
            host: ^host,
            port: ^port,
            path: "/" <> _ = path,
            userinfo: nil,
            query: nil,
            fragment: nil
          }} <- URI.new(redirect_uri) do
      not String.starts_with?(path, "//") and not String.contains?(path, "\\")
    else
      _ -> false
    end
  end
end
