defmodule BorutaWeb.Oauth.TokenController do
  @behaviour Boruta.Oauth.TokenApplication
  @behaviour Boruta.Openid.DirectPostApplication

  use BorutaWeb, :controller
  import Boruta.Config, only: [issuer: 0]

  alias Boruta.Oauth
  alias Boruta.Oauth.Error
  alias Boruta.Oauth.ResourceOwner
  alias Boruta.Oauth.TokenResponse
  alias Boruta.Openid
  alias Boruta.Openid.DirectPostResponse
  alias BorutaAuth.GatewaySession
  alias BorutaIdentity.Accounts.Machine
  alias BorutaIdentity.Accounts.Sessions
  alias BorutaIdentity.IdentityProviders.Backend
  alias BorutaIdentityWeb.Authenticable
  alias BorutaWeb.OauthView
  alias BorutaWeb.PresentationAuthorization.Hybrid
  alias BorutaWeb.PresentationServer

  def token(%Plug.Conn{} = conn, _params) do
    conn |> Oauth.token(__MODULE__)
  end

  @impl Boruta.Oauth.TokenApplication
  def token_success(conn, %TokenResponse{} = response) do
    case Hybrid.exchange_claims(conn.secret_key_base, response) do
      {:ok, response} ->
        render_token_response(conn, response)

      {:error, :invalid_presentation_claims} ->
        token_error(put_resp_header(conn, "cache-control", "no-store"), %Error{
          status: :internal_server_error,
          error: :server_error,
          error_description: "Could not issue the presentation ID token."
        })
    end
  end

  defp render_token_response(conn, response) do
    # TODO get grant_type from response
    :telemetry.execute(
      [:authorization, :token, :success],
      %{},
      %{
        client_id: response.token.client.id,
        sub: response.token.sub,
        scope: response.token.scope,
        token_type: response.token_type,
        expires_in: response.expires_in
      }
    )

    conn
    |> put_view(OauthView)
    |> put_resp_header("pragma", "no-cache")
    |> put_resp_header("cache-control", "no-store")
    |> render("token.json", response: response)
  end

  @impl Boruta.Oauth.TokenApplication
  def token_error(conn, %Error{status: status, error: error, error_description: error_description}) do
    # TODO get client_id and grant_type from error
    :telemetry.execute(
      [:authorization, :token, :failure],
      %{},
      %{
        status: status,
        error: error,
        error_description: error_description
      }
    )

    conn
    |> put_status(status)
    |> put_view(OauthView)
    |> render("error.json", error: error, error_description: error_description)
  end

  def direct_post(conn, %{"code_id" => code_id} = params) do
    direct_post_params = %{
      code_id: code_id,
      metadata_policy: params["metadata_policy"]
    }

    direct_post_params =
      case params do
        %{"id_token" => id_token} -> Map.put(direct_post_params, :id_token, id_token)
        %{"vp_token" => vp_token} -> Map.put(direct_post_params, :vp_token, vp_token)
        %{} -> direct_post_params
      end

    direct_post_params =
      case params do
        %{"presentation_submission" => presentation_submission} ->
          Map.put(direct_post_params, :presentation_submission, presentation_submission)

        %{} ->
          direct_post_params
      end

    Openid.direct_post(conn, direct_post_params, __MODULE__)
  end

  @impl Boruta.Openid.DirectPostApplication
  def code_not_found(conn) do
    emit_direct_post_failure(
      conn,
      :not_found,
      :not_found,
      "Direct post code not found."
    )

    send_resp(conn, 404, "")
  end

  @impl Boruta.Openid.DirectPostApplication
  def authentication_failure(conn, %Error{
        redirect_uri: nil,
        status: status,
        error: error,
        error_description: error_description
      }) do
    emit_direct_post_failure(conn, status, error, error_description)

    conn
    |> put_status(status)
    |> put_view(OauthView)
    |> render("error.json", error: error, error_description: error_description)
  end

  def authentication_failure(
        conn,
        %Error{status: status, error: error, error_description: error_description} = oauth_error
      ) do
    emit_direct_post_failure(conn, status, error, error_description)

    redirect(conn, external: Error.redirect_to_url(oauth_error))
  end

  @impl Boruta.Openid.DirectPostApplication
  def direct_post_success(conn, %DirectPostResponse{vp_token: vp_token} = response)
      when not is_nil(vp_token) do
    {:ok, %{"kid" => kid}} = Joken.peek_header(vp_token)
    emit_direct_post_success(response)

    case tl(String.split(response.code.response_type, " ")) do
      [] ->
        query =
          %{
            code: response.code.value,
            state: response.state
          }
          |> URI.encode_query()

        callback_uri = URI.parse(response.redirect_uri)

        callback_uri =
          %{callback_uri | host: callback_uri.host || "", query: query}
          |> URI.to_string()

        if GatewaySession.wallet_presentation_state?(response.code.state) do
          PresentationServer.wallet_completed(
            response.code.previous_code,
            response.code.value,
            response.id_token
          )
        else
          PresentationServer.authenticated(response.code.value, callback_uri, response.id_token)
        end

        redirect(conn, external: callback_uri)

      response_types ->
        params = %{
          "client_id" => kid,
          "response_type" => Enum.join(response_types, " "),
          "client_metadata" => "{}",
          "scope" => next_authorize_scope(response.code, response_types),
          "state" => response.code.state,
          "code" => response.code.value,
          "redirect_uri" => response.redirect_uri
        }

        redirect_uri = issuer() <> Routes.authorize_path(conn, :authorize, params)

        PresentationServer.authenticated(response.code.value, redirect_uri, response.id_token)
        redirect(conn, external: redirect_uri)
    end
  end

  def direct_post_success(
        conn,
        %DirectPostResponse{id_token: id_token, error: %Error{}} = response
      )
      when not is_nil(id_token) do
    {:ok, %{"kid" => kid}} = Joken.peek_header(id_token)
    emit_direct_post_success(response)

    params = %{
      "client_id" => kid,
      "response_type" => response.code.response_type,
      "client_metadata" => "{}",
      "scope" => next_authorize_scope(response.code, String.split(response.code.response_type)),
      "state" => response.code.state,
      "code" => response.code.value,
      "redirect_uri" => response.redirect_uri,
      "presentation_definition" =>
        encode_presentation_definition(response.code.presentation_definition)
    }

    redirect_uri = issuer() <> Routes.authorize_path(conn, :authorize, params)

    redirect(conn, external: redirect_uri)
  end

  def direct_post_success(conn, %DirectPostResponse{id_token: id_token, code: code} = response)
      when not is_nil(id_token) do
    with {:ok, %{"kid" => kid}} <- Joken.peek_header(id_token),
         true <- kid == code.sub,
         {:ok, machine} <- Machine.domain_user!(%ResourceOwner{sub: id_token}, Backend.default!()),
         {:ok, machine, session_token} <- Sessions.create_user_session(machine) do
      conn =
        conn
        |> fetch_session()
        |> Authenticable.store_user_session(session_token, code.sub)
        |> put_session(:machine_authorization, %{
          code: code.value,
          client_id: code.sub,
          user_id: machine.id
        })

      emit_direct_post_success(response)
      redirect_after_machine_authentication(conn, response, kid, machine)
    else
      _ ->
        authentication_failure(conn, %Error{
          status: :unauthorized,
          error: :invalid_resource_owner,
          error_description: "Machine authentication failed."
        })
    end
  end

  defp redirect_after_machine_authentication(conn, response, kid, machine) do
    case tl(String.split(response.code.response_type, " ")) do
      [] ->
        query =
          %{
            code: response.code.value,
            state: response.state
          }
          |> URI.encode_query()

        callback_uri = URI.parse(response.redirect_uri)

        callback_uri =
          %{callback_uri | host: callback_uri.host || "", query: query}
          |> URI.to_string()

        redirect(conn, external: callback_uri)

      response_types ->
        params = %{
          "client_id" => kid,
          "response_type" => Enum.join(response_types, " "),
          "client_metadata" => "{}",
          "scope" => next_authorize_scope(response.code, response_types),
          "state" => response.code.state,
          "code" => response.code.value,
          "redirect_uri" => response.redirect_uri,
          "presentation_definition" =>
            encode_presentation_definition(response.code.presentation_definition)
        }

        redirect_uri = issuer() <> Routes.authorize_path(conn, :authorize, params)

        unless GatewaySession.wallet_presentation_state?(response.code.state) do
          PresentationServer.authenticated(response.code.value, redirect_uri, machine)
        end

        redirect(conn, external: redirect_uri)
    end
  end

  defp encode_presentation_definition(nil), do: nil

  defp encode_presentation_definition(presentation_definition)
       when is_binary(presentation_definition),
       do: presentation_definition

  defp encode_presentation_definition(presentation_definition),
    do: Jason.encode!(presentation_definition)

  defp next_authorize_scope(%{scope: scope, requested_scope: requested_scope}, ["vp_token" | _]) do
    [scope, requested_scope]
    |> Enum.flat_map(&Boruta.Oauth.Scope.split/1)
    |> Enum.uniq()
    |> Enum.join(" ")
  end

  defp next_authorize_scope(%{scope: scope}, _response_types), do: scope

  defp emit_direct_post_success(%DirectPostResponse{code: code}) do
    :telemetry.execute(
      [:authorization, :direct_post, :success],
      %{},
      %{
        client_id: code.client && code.client.id,
        sub: code.sub,
        code_id: code.id,
        response_type: code.response_type,
        requested_scope: code.requested_scope
      }
    )
  end

  defp emit_direct_post_failure(conn, status, error, error_description) do
    :telemetry.execute(
      [:authorization, :direct_post, :failure],
      %{},
      %{
        code_id: conn.path_params["code_id"],
        status: status,
        error: error,
        error_description: error_description
      }
    )
  end
end
