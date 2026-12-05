defmodule BorutaGateway.Authorization do
  @moduledoc false
  alias BorutaGateway.Authorization.{HttpBasic, OauthBearer, OauthSession}
  alias BorutaGateway.Upstreams.Upstream

  @callback authorize(binary(), binary(), Upstream.t(), binary()) :: tuple()

  def authorize(payload, method, upstream, scheme \\ "http")

  def authorize(payload, method, %Upstream{} = upstream, scheme) do
    case OauthSession.code_callback_request(payload, method, upstream, scheme) do
      :ordinary_request -> authorize_request(payload, method, upstream, scheme)
      result -> result
    end
  end

  defp authorize_request(_payload, _method, %Upstream{authorize: false}, _scheme), do: {:ok, nil}

  defp authorize_request(payload, method, %Upstream{} = upstream, scheme) do
    case Upstream.authorization_type(upstream) do
      "http_basic" ->
        HttpBasic.authorize(payload, method, upstream, scheme)

      "oauth_bearer" ->
        OauthBearer.authorize(payload, method, upstream, scheme)

      type when type in ["oauth_session", "oauth_server_session"] ->
        OauthSession.authorize(payload, method, upstream, scheme)

      _ ->
        BorutaGateway.Authorization.Helpers.unauthorized(upstream, nil)
    end
  end
end
