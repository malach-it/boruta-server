defmodule BorutaAdminWeb.UpstreamView do
  use BorutaAdminWeb, :view
  alias BorutaAdminWeb.UpstreamView
  alias BorutaGateway.Upstreams.Upstream

  def render("index.json", %{upstreams: upstreams}) do
    data =
      Enum.map(upstreams, fn {node_name, upstreams} ->
        {node_name, render_many(upstreams, UpstreamView, "upstream.json")}
      end)
      |> Enum.into(%{})

    %{data: data}
  end

  def render("node_list.json", %{nodes: nodes}) do
    %{data: Enum.filter(nodes, &is_binary/1)}
  end

  def render("show.json", %{upstream: upstream}) do
    %{data: render_one(upstream, UpstreamView, "upstream.json")}
  end

  def render("upstream.json", %{upstream: upstream}) do
    %{
      id: upstream.id,
      node_name: upstream.node_name,
      virtual_host: upstream.virtual_host,
      scheme: upstream.scheme,
      host: upstream.host,
      port: upstream.port,
      uris: upstream.uris,
      strip_uri: upstream.strip_uri,
      authorize: upstream.authorize,
      authorization_type: Upstream.authorization_type(upstream),
      oauth_session_flow: upstream.oauth_session_flow,
      oauth_session_wallet_uri: upstream.oauth_session_wallet_uri,
      oauth_session_client_id: upstream.oauth_session_client_id,
      oauth_session_redirect_uri: upstream.oauth_session_redirect_uri,
      forward_basic_auth_token: upstream.forward_basic_auth_token,
      required_scopes: upstream.required_scopes,
      error_content_type: upstream.error_content_type,
      forbidden_response: upstream.forbidden_response,
      unauthorized_response: upstream.unauthorized_response,
      forwarded_token_signature_alg: upstream.forwarded_token_signature_alg,
      forwarded_token_secret: upstream.forwarded_token_secret,
      forwarded_token_private_key: upstream.forwarded_token_private_key,
      forwarded_token_public_key: upstream.forwarded_token_public_key,
      mtls_enabled: upstream.mtls_enabled,
      rate_limit_enabled: upstream.rate_limit_enabled,
      rate_limit_count: upstream.rate_limit_count,
      rate_limit_time_unit: upstream.rate_limit_time_unit,
      rate_limit_penality: upstream.rate_limit_penality,
      rate_limit_timeout: upstream.rate_limit_timeout,
      rate_limit_memory_length: upstream.rate_limit_memory_length,
      noise_cancelling_enabled: upstream.noise_cancelling_enabled,
      noise_cancelling_configured: is_binary(upstream.noise_cancelling_model)
    }
  end
end
