defmodule BorutaWeb.AuthorizeError do
  @enforce_keys [:message]
  defexception [:message, :plug_status]
end

defmodule BorutaWeb.Oauth.AuthorizeController do
  @dialyzer :no_match
  @behaviour Boruta.Oauth.AuthorizeApplication

  use BorutaWeb, :controller

  import BorutaIdentityWeb.Authenticable,
    only: [
      request_param: 1,
      identity_request_params: 1,
      prepare_request_param: 1,
      get_user_session: 1,
      remove_user_session: 2
    ]

  alias Boruta.ClientsAdapter
  alias Boruta.Oauth
  alias Boruta.Oauth.AuthorizationSuccess
  alias Boruta.Oauth.AuthorizeResponse
  alias Boruta.Oauth.Error
  alias Boruta.Oauth.ResourceOwner
  alias Boruta.Openid.CredentialOfferResponse
  alias Boruta.Openid.SiopV2Response
  alias Boruta.Openid.VerifiablePresentationResponse
  alias BorutaAuth.GatewaySession
  alias BorutaIdentity.Accounts
  alias BorutaIdentity.Accounts.Deliveries
  alias BorutaIdentity.Accounts.Sessions
  alias BorutaIdentity.Accounts.User
  alias BorutaIdentity.Accounts.VerifiableCredentials
  alias BorutaIdentity.Accounts.VerifiablePresentations
  alias BorutaIdentity.IdentityProviders
  alias BorutaIdentity.IdentityProviders.IdentityProvider
  alias BorutaIdentity.ResourceOwners
  alias BorutaIdentityWeb.MachineSession
  alias BorutaIdentityWeb.Router.Helpers, as: IdentityRoutes
  alias BorutaIdentityWeb.TemplateView
  alias BorutaWeb.PresentationServer

  @siopv2_response_types ["id_token", "code"]
  @public_response_types @siopv2_response_types ++ ["vp_token"]
  @presentation_timeout 300_000

  def authorize(%Plug.Conn{} = conn, _params) do
    conn = conn |> put_unsigned_request() |> prepare_request_param()

    {conn, current_user} =
      case conn.assigns[:current_user] do
        %User{account_type: "machine"} ->
          case MachineSession.from_session_authorize(conn) do
            nil ->
              _ = Sessions.delete_session(get_user_session(conn))
              {remove_user_session(conn, conn.query_params["client_id"]), nil}

            user ->
              {conn, user}
          end

        user ->
          {conn, user}
      end

    conn = assign(conn, :current_user, current_user)

    with {:unchanged, conn} <- prompt_redirection(conn, current_user),
         {:unchanged, conn} <- max_age_redirection(conn, current_user),
         {:unchanged, conn} <- public_client?(conn),
         {:unchanged, conn} <- check_preauthorized(conn),
         {:unchanged, conn} <- redirect_if_mfa_required(conn, current_user),
         {:unchanged, conn} <- preauthorize(conn, current_user) do
      redirect(conn,
        to:
          IdentityRoutes.user_session_path(
            BorutaIdentityWeb.Endpoint,
            :new,
            identity_request_params(conn)
          )
      )
    else
      {:preauthorized, conn} ->
        do_authorize(conn, current_user)

      {:preauthorize, conn} ->
        conn

      {:redirected, conn} ->
        conn
    end
  end

  def authenticated?(conn, %{"code" => code}) do
    case BorutaWeb.PresentationAuthorization.context(conn, code) do
      {:ok, context} -> presentation_events(conn, code, context)
      :error -> send_resp(conn, 401, "Invalid presentation authorization context.")
    end
  end

  defp presentation_events(conn, code, context) do
    PresentationServer.start_presentation(code)

    conn =
      conn
      |> put_resp_header("content-type", "text/event-stream")
      |> put_resp_header("cache-control", "no-store")
      |> send_chunked(200)

    result =
      receive do
        {:wallet_completed, presentation_code, id_token} when is_map(context) ->
          result =
            BorutaWeb.PresentationAuthorization.complete_wallet(
              conn,
              code,
              presentation_code,
              context,
              id_token
            )

          presentation_event(conn, result)

        {:authenticated, redirect_uri, machine_user} when is_map(machine_user) ->
          case preferred_response_mode(machine_user) do
            "direct_post" ->
              chunk(
                conn,
                "event: message\ndata: wallet requested a same device authorization\n\n"
              )

            _ ->
              presentation_event(conn, {:ok, redirect_uri})
          end

        {:authenticated, redirect_uri, id_token} ->
          result =
            if context,
              do: BorutaWeb.PresentationAuthorization.complete(conn, code, context, id_token),
              else: {:ok, redirect_uri}

          presentation_event(conn, result)

        {:message, message} ->
          chunk(conn, "event: message\ndata: #{message}\n\n")
      after
        @presentation_timeout ->
          PresentationServer.cancel_presentation(code)
          chunk(conn, "event: timeout\ndata: timeout\n\n")
      end

    case result do
      {:ok, streamed_conn} -> streamed_conn
      {:error, _} -> conn
    end
  end

  defp presentation_event(conn, {:ok, url}),
    do: chunk(conn, "event: authenticated\ndata: #{url}\n\n")

  defp presentation_event(conn, {:error, _reason}),
    do: chunk(conn, "event: message\ndata: Presentation authorization failed.\n\n")

  def public_client?(conn) do
    if public_client_request?(conn) do
      {:preauthorized, conn}
    else
      {:unchanged, conn}
    end
  end

  defp public_client_request?(
         %Plug.Conn{
           query_params: %{
             "response_type" => _response_type,
             "client_metadata" => _client_metadata
           }
         } = conn
       ),
       do: first_response_type(conn) in @public_response_types

  defp public_client_request?(_conn), do: false

  defp first_response_type(%Plug.Conn{query_params: %{"response_type" => response_type}})
       when is_binary(response_type),
       do: response_type |> String.split(" ") |> List.first()

  defp first_response_type(_conn), do: nil

  defp redirect_if_mfa_required(conn, current_user) do
    case ensure_mfa(conn, current_user) do
      :ok ->
        {:unchanged, conn}

      {:error, action, reason} ->
        case get_session(conn, :session_chosen) do
          true ->
            conn =
              conn
              |> put_flash(:warning, reason)
              |> redirect(
                to:
                  IdentityRoutes.user_session_path(
                    BorutaIdentityWeb.Endpoint,
                    action,
                    identity_request_params(conn)
                  )
              )

            {:redirected, conn}

          _ ->
            conn =
              conn
              |> put_flash(:warning, reason)
              |> redirect(
                to:
                  IdentityRoutes.choose_session_path(
                    BorutaIdentityWeb.Endpoint,
                    :index,
                    identity_request_params(conn)
                  )
              )

            {:redirected, conn}
        end
    end
  end

  defp ensure_mfa(%Plug.Conn{query_params: query_params} = conn, current_user) do
    identity_provider =
      IdentityProviders.get_identity_provider_by_client_id(query_params["client_id"]) ||
        IdentityProviders.get_identity_provider_by_client_id(ClientsAdapter.public!().id)

    totp_authenticated = (get_session(conn, :totp_authenticated) || %{})[get_user_session(conn)]

    webauthn_authenticated =
      (get_session(conn, :webauthn_authenticated) || %{})[get_user_session(conn)]

    do_enforce_mfa(identity_provider, current_user, totp_authenticated, webauthn_authenticated)
  end

  defp do_enforce_mfa(
         %IdentityProvider{enforce_totp: false, enforce_webauthn: false},
         %User{totp_registered_at: nil, webauthn_registered_at: nil},
         _totp_authenticated,
         _webauthn_authenticated
       ) do
    :ok
  end

  defp do_enforce_mfa(
         %IdentityProvider{webauthnable: true},
         %User{webauthn_registered_at: %DateTime{}},
         _totp_authenticated,
         webauthn_authenticated
       ) do
    case webauthn_authenticated do
      true ->
        :ok

      _ ->
        {:error, :initialize_webauthn, "Multi factor authentication required."}
    end
  end

  defp do_enforce_mfa(
         %IdentityProvider{totpable: true},
         %User{totp_registered_at: %DateTime{}},
         totp_authenticated,
         _webauthn_authenticated
       ) do
    case totp_authenticated do
      true ->
        :ok

      _ ->
        {:error, :initialize_totp, "Multi factor authentication required."}
    end
  end

  defp do_enforce_mfa(
         %IdentityProvider{enforce_webauthn: true},
         %User{webauthn_registered_at: nil},
         _totp_authenticated,
         webauthn_authenticated
       ) do
    case webauthn_authenticated do
      true ->
        :ok

      _ ->
        {:error, :initialize_webauthn, "Multi factor authentication required."}
    end
  end

  defp do_enforce_mfa(
         %IdentityProvider{enforce_totp: true},
         %User{totp_registered_at: nil},
         totp_authenticated,
         _webauthn_authenticated
       ) do
    case totp_authenticated do
      true ->
        :ok

      _ ->
        {:error, :initialize_totp, "Multi factor authentication required."}
    end
  end

  defp do_enforce_mfa(_identity_provider, _user, _totp_authenticated, _webauthn_authenticated) do
    :ok
  end

  defp check_preauthorized(conn) do
    case get_session(conn, :preauthorizations) do
      nil ->
        {:unchanged, conn}

      preauthorizations ->
        case Map.get(preauthorizations, request_param(conn), false) do
          false ->
            {:unchanged, conn}

          true ->
            preauthorizations = get_session(conn, :preauthorizations) || %{}

            {:preauthorized,
             conn
             |> put_session(
               :preauthorizations,
               Map.delete(preauthorizations, request_param(conn))
             )}
        end
    end
  end

  defp max_age_redirection(
         %Plug.Conn{query_params: %{"max_age" => max_age}} = conn,
         %User{} = current_user
       ) do
    case login_expired?(current_user, max_age) do
      true ->
        conn =
          redirect(conn,
            to:
              IdentityRoutes.user_session_path(
                BorutaIdentityWeb.Endpoint,
                :delete,
                identity_request_params(conn)
              )
          )

        {:redirected, conn}

      false ->
        {:unchanged, conn}
    end
  end

  defp max_age_redirection(conn, _current_user), do: {:unchanged, conn}

  defp prompt_redirection(
         %Plug.Conn{query_params: %{"prompt" => "none"} = query_params} = conn,
         nil
       ) do
    if public_client_request?(conn) do
      {:unchanged, conn}
    else
      {:redirected, prompt_none_error(conn, query_params, "User is not logged in.")}
    end
  end

  defp prompt_redirection(
         %Plug.Conn{query_params: %{"prompt" => "none"} = query_params} = conn,
         current_user
       ) do
    if public_client_request?(conn) || prompt_none_preauthorized?(conn) do
      prompt_none_mfa_redirection(conn, query_params, current_user)
    else
      {:redirected, prompt_none_error(conn, query_params, "User authorization is required.")}
    end
  end

  defp prompt_redirection(%Plug.Conn{query_params: %{"prompt" => "login"}} = conn, _current_user) do
    conn =
      redirect(conn,
        to:
          IdentityRoutes.user_session_path(
            BorutaIdentityWeb.Endpoint,
            :delete,
            identity_request_params(conn)
          )
      )

    {:redirected, conn}
  end

  defp prompt_redirection(conn, _current_user), do: {:unchanged, conn}

  defp prompt_none_mfa_redirection(conn, query_params, current_user) do
    case ensure_mfa(conn, current_user) do
      :ok ->
        {:unchanged, conn}

      {:error, _action, reason} ->
        {:redirected, prompt_none_error(conn, query_params, reason)}
    end
  end

  defp prompt_none_preauthorized?(conn) do
    conn
    |> get_session(:preauthorizations)
    |> case do
      nil -> false
      preauthorizations -> Map.get(preauthorizations, request_param(conn), false)
    end
  end

  defp prompt_none_error(conn, query_params, reason) do
    authorize_error(conn, %Error{
      status: :unauthorized,
      format: :fragment,
      redirect_uri: query_params["redirect_uri"],
      error: :login_required,
      error_description: reason
    })
  end

  defp preauthorize(conn, nil), do: {:unchanged, conn}

  defp preauthorize(conn, current_user) do
    conn =
      conn
      |> Oauth.preauthorize(
        resource_owner(conn, current_user),
        __MODULE__
      )

    {:preauthorize, conn}
  end

  defp do_authorize(conn, current_user) do
    client_id = conn.query_params["client_id"]
    scope = conn.query_params["scope"]
    # TODO invert dependency
    case initial_public_authorization?(conn, current_user) ||
           Accounts.consented?(current_user, client_id, Oauth.Scope.split(scope)) do
      true ->
        conn
        |> delete_session(:preauthorizations)
        |> Oauth.authorize(
          resource_owner(conn, current_user),
          __MODULE__
        )

      false ->
        case conn.query_params["prompt"] do
          "none" ->
            prompt_none_error(conn, conn.query_params, "User authorization is required.")

          _ ->
            redirect(conn,
              to:
                IdentityRoutes.user_consent_path(
                  BorutaIdentityWeb.Endpoint,
                  :index,
                  identity_request_params(conn)
                )
            )
        end
    end
  end

  defp initial_public_authorization?(conn, current_user) do
    if public_client_request?(conn) && is_nil(conn.query_params["code"]) do
      case first_response_type(conn) do
        response_type when response_type in @siopv2_response_types -> true
        "vp_token" -> is_nil(current_user)
        _ -> false
      end
    else
      false
    end
  end

  @impl Boruta.Oauth.AuthorizeApplication
  def preauthorize_success(conn, %AuthorizationSuccess{
        sub: "did:" <> _key,
        response_types: response_types
      }) do
    case Enum.map(@public_response_types, &String.split(&1, " "))
         |> List.first()
         |> Enum.member?(List.first(response_types)) do
      true ->
        current_user = conn.assigns[:current_user]
        do_authorize(conn, current_user)

      false ->
        preauthorize_success(conn, :preauthorized)
    end
  end

  def preauthorize_success(conn, _authorization) do
    session_chosen? = get_session(conn, :session_chosen) || false
    preauthorizations = get_session(conn, :preauthorizations) || %{}

    case session_chosen? do
      true ->
        conn
        |> put_session(
          :preauthorizations,
          Map.merge(preauthorizations, %{request_param(conn) => true})
        )
        |> preauthorize_redirect(
          to:
            IdentityRoutes.user_consent_path(
              BorutaIdentityWeb.Endpoint,
              :index,
              identity_request_params(conn)
            )
        )

      false ->
        conn
        |> preauthorize_redirect(
          to:
            IdentityRoutes.choose_session_path(
              BorutaIdentityWeb.Endpoint,
              :index,
              identity_request_params(conn)
            )
        )
    end
  end

  defp preauthorize_redirect(conn, opts) do
    with_session_capacity(conn, &redirect(&1, opts))
  end

  defp with_session_capacity(conn, next) do
    client_id =
      BorutaIdentityWeb.Authenticable.client_id_from_request(conn) ||
        conn.query_params["client_id"]

    case BorutaWeb.SessionCookie.clean_if_oversized(conn, client_id, request_param(conn)) do
      {:ok, conn} ->
        next.(conn)

      {:error, _conn} ->
        raise BorutaIdentity.Accounts.IdentityProviderError,
              "Unprocessable request, session is too large."
    end
  end

  @impl Boruta.Oauth.AuthorizeApplication
  def preauthorize_error(conn, error) do
    session_chosen? = get_session(conn, :session_chosen) || false

    case {session_chosen?, conn.assigns[:current_user]} do
      {true, _current_user} ->
        authorize_error(conn, error)

      {false, _current_user} ->
        case request_param(conn) do
          "" ->
            authorize_error(conn, error)

          _request ->
            conn
            |> redirect(
              to:
                IdentityRoutes.choose_session_path(
                  BorutaIdentityWeb.Endpoint,
                  :index,
                  identity_request_params(conn)
                )
            )
        end
    end
  end

  @impl Boruta.Oauth.AuthorizeApplication
  def authorize_success(
        %Plug.Conn{query_params: query_params} = conn,
        %AuthorizeResponse{} = response
      ) do
    # TODO get client_id, grant_type and resource_owner from response
    client_id = query_params["client_id"]
    current_user = conn.assigns[:current_user]

    emit_authorize_success_event(
      response.type,
      response.response_mode,
      response.expires_in,
      client_id,
      current_user && current_user.id,
      (response.code && response.code.scope) ||
        (response.access_token && response.access_token.scope)
    )

    conn
    |> delete_session(:session_chosen)
    |> redirect(external: AuthorizeResponse.redirect_to_url(response))
  end

  def authorize_success(%Plug.Conn{} = conn, %SiopV2Response{} = response) do
    wallet_initiated = GatewaySession.wallet_presentation_state?(response.code.state)

    cond do
      wallet_initiated && response.code.previous_code ->
        message = "No presentation definition was supplied."
        PresentationServer.message(response.code.previous_code, message)
        send_resp(conn, 400, message)

      wallet_initiated || presentation_response_mode(conn, response) == "post" ->
        conn
        |> BorutaWeb.PresentationAuthorization.bind_wallet_initiated(response)
        |> render_presentation(%{response | response_mode: "post"})

      true ->
        redirect_to_presentation(conn, response)
    end
  end

  def authorize_success(%Plug.Conn{} = conn, %VerifiablePresentationResponse{} = response) do
    wallet_continuation =
      GatewaySession.wallet_presentation_state?(response.code.state) &&
        response.code.previous_code

    if wallet_continuation || presentation_response_mode(conn, response) == "direct_post" do
      redirect_to_presentation(conn, response)
    else
      conn
      |> BorutaWeb.PresentationAuthorization.bind(response)
      |> render_presentation(%{response | response_mode: "post"})
    end
  end

  def authorize_success(
        %Plug.Conn{query_params: query_params} = conn,
        %CredentialOfferResponse{tx_code: tx_code, tx_code_required: true} = response
      ) do
    current_user = conn.assigns[:current_user]

    case IdentityProviders.get_identity_provider_by_client_id(query_params["client_id"]) do
      %IdentityProvider{} = identity_provider ->
        template =
          IdentityProviders.get_identity_provider_template!(
            identity_provider.id,
            :credential_offer
          )

        case Deliveries.deliver_tx_code(identity_provider.backend, current_user, tx_code) do
          :ok ->
            credential_offer_uri = credential_offer_uri(response)

            case preferred_response_mode(current_user) do
              "direct_post" ->
                redirect(conn, external: credential_offer_uri)

              _ ->
                conn =
                  conn
                  |> delete_session(:session_chosen)
                  |> put_layout(false)
                  |> put_view(TemplateView)
                  |> render("template.html",
                    template: template,
                    assigns: %{
                      resource_owner: response.code.resource_owner,
                      credential_offer_uri: credential_offer_uri,
                      code: response.code.value
                    }
                  )

                emit_credential_offer_authorize_success_event(response)
                conn
            end

          {:error, _error} ->
            {:error, :bad_request}
        end

      nil ->
        raise BorutaIdentity.Accounts.IdentityProviderError,
              "identity provider not configured for given OAuth client. Please contact your administrator."
    end
  end

  def authorize_success(
        %Plug.Conn{query_params: query_params} = conn,
        %CredentialOfferResponse{} = response
      ) do
    client_id =
      case query_params["client_id"] do
        "did" <> _key ->
          ClientsAdapter.public!().id

        client_id ->
          client_id
      end

    current_user = conn.assigns[:current_user]
    credential_offer_uri = credential_offer_uri(response)

    case preferred_response_mode(current_user) do
      "direct_post" ->
        redirect(conn, external: credential_offer_uri)

      _ ->
        case IdentityProviders.get_identity_provider_by_client_id(client_id) do
          %IdentityProvider{} = identity_provider ->
            template =
              IdentityProviders.get_identity_provider_template!(
                identity_provider.id,
                :credential_offer
              )

            conn =
              conn
              |> delete_session(:session_chosen)
              |> put_layout(false)
              |> put_view(TemplateView)
              |> render("template.html",
                template: template,
                assigns: %{
                  resource_owner: response.code.resource_owner,
                  credential_offer_uri: credential_offer_uri,
                  code: response.code.value
                }
              )

            emit_credential_offer_authorize_success_event(response)
            conn

          nil ->
            raise BorutaIdentity.Accounts.IdentityProviderError,
                  "identity provider not configured for given OAuth client. Please contact your administrator."
        end
    end
  end

  @impl Boruta.Oauth.AuthorizeApplication
  def authorize_error(
        %Plug.Conn{} = conn,
        %Error{status: :unauthorized, error: :login_required} = error
      ) do
    redirect(conn, external: Error.redirect_to_url(error))
  end

  def authorize_error(
        %Plug.Conn{} = conn,
        %Error{status: :unauthorized, error: :invalid_resource_owner} = error
      ) do
    emit_authorize_error_event(conn, error)

    conn
    |> delete_authentication_sessions()
    |> redirect(
      to:
        IdentityRoutes.user_session_path(
          BorutaIdentityWeb.Endpoint,
          :new,
          identity_request_params(conn)
        )
    )
  end

  def authorize_error(conn, %Error{format: format} = error)
      when not is_nil(format) do
    emit_authorize_error_event(conn, error)

    conn
    |> delete_authentication_sessions()
    |> redirect(external: Error.redirect_to_url(error))
  end

  def authorize_error(
        conn,
        %Error{status: status, error_description: error_description} = error
      ) do
    emit_authorize_error_event(conn, error)

    conn
    |> delete_authentication_sessions()
    |> put_status(status)

    raise %BorutaWeb.AuthorizeError{message: error_description, plug_status: status}
  end

  defp presentation_response_mode(conn, response) do
    preferred_response_mode(conn.assigns[:current_user]) || response.response_mode
  end

  defp redirect_to_presentation(conn, %module{} = response) do
    emit_code_authorize_success_event(response.code, "direct_post")

    redirect(conn,
      external:
        module.redirect_to_deeplink(%{response | response_mode: "direct_post"}, fn code ->
          uri = URI.parse(Boruta.Config.issuer())

          %{uri | path: Routes.token_path(conn, :direct_post, code)}
          |> URI.to_string()
        end)
    )
  end

  defp render_presentation(conn, %module{} = response) do
    {:ok, idp} = Accounts.Utils.client_identity_provider(response.client.id)

    template =
      IdentityProviders.get_identity_provider_template!(idp.id, :cross_device_presentation)

    emit_code_authorize_success_event(response.code, response.response_mode)

    conn
    |> put_layout(false)
    |> put_view(TemplateView)
    |> render("template.html",
      template: template,
      assigns: %{
        resource_owner: response.code.resource_owner,
        presentation_deeplink:
          module.redirect_to_deeplink(response, fn code ->
            uri = URI.parse(Boruta.Config.issuer())

            %{uri | path: Routes.token_path(conn, :direct_post, code)}
            |> URI.to_string()
          end),
        code: response.code.value
      }
    )
  end

  defp delete_authentication_sessions(conn) do
    conn
    |> delete_session(:session_chosen)
    |> delete_session(:totp_authenticated)
    |> delete_session(:webauthn_authenticated)
  end

  defp emit_authorize_error_event(%Plug.Conn{query_params: query_params} = conn, error) do
    # TODO get client_id and grant_type from error
    client_id = query_params["client_id"]
    current_user = conn.assigns[:current_user]

    :telemetry.execute(
      [:authorization, :authorize, :failure],
      %{},
      %{
        status: error.status,
        error: error.error,
        error_description: error.error_description,
        client_id: client_id,
        current_user: current_user
      }
    )
  end

  defp emit_credential_offer_authorize_success_event(%CredentialOfferResponse{code: code}) do
    emit_code_authorize_success_event(code, nil)
  end

  defp emit_code_authorize_success_event(code, response_mode) do
    expires_in =
      case code.expires_at do
        expires_at when is_integer(expires_at) ->
          max(expires_at - System.system_time(:second), 0)

        _expires_at ->
          nil
      end

    emit_authorize_success_event(
      code.type,
      response_mode,
      expires_in,
      code.client && code.client.id,
      code.sub,
      code.scope
    )
  end

  defp emit_authorize_success_event(type, response_mode, expires_in, client_id, sub, scope) do
    :telemetry.execute(
      [:authorization, :authorize, :success],
      %{},
      %{
        type: type,
        response_mode: response_mode,
        expires_in: expires_in,
        client_id: client_id,
        sub: sub,
        scope: scope
      }
    )
  end

  defp login_expired?(current_user, max_age) do
    now = DateTime.utc_now() |> DateTime.to_unix()

    with "" <> max_age <- max_age,
         {max_age, ""} <- Integer.parse(max_age),
         true <- now - DateTime.to_unix(current_user.last_login_at) >= max_age do
      true
    else
      _ -> false
    end
  end

  defp put_unsigned_request(%Plug.Conn{query_params: query_params} = conn) do
    signed_request =
      with request <- Map.get(query_params, "request", ""),
           {:ok, params} <-
             BorutaIdentityWeb.Token.verify(
               request,
               BorutaIdentityWeb.Token.application_signer()
             ) do
        params
      else
        _ -> %{}
      end

    query_params = Map.merge(query_params, signed_request)

    %{conn | query_params: query_params}
  end

  defp resource_owner(conn, current_user) do
    current_user = current_user || %User{}
    scope = conn.query_params["scope"] || ""

    %ResourceOwner{
      sub: machine_sub(current_user) || resource_owner_sub(current_user) || public_sub(conn),
      username: current_user.username,
      last_login_at: current_user.last_login_at,
      blocked: current_user.blocked,
      extra_claims: ResourceOwners.extra_claims(current_user, scope),
      authorization_details: VerifiableCredentials.authorization_details(current_user, scope),
      credential_configuration: VerifiableCredentials.credential_configuration(current_user),
      presentation_configuration: VerifiablePresentations.presentation_configuration(current_user)
    }
  end

  defp machine_sub(%User{account_type: "machine", uid: "did:" <> _key = did}), do: did
  defp machine_sub(_user), do: nil

  defp resource_owner_sub(user), do: user.id

  defp public_sub(conn) do
    if public_client_request?(conn), do: conn.query_params["client_id"]
  end

  defp preferred_response_mode(%{metadata: %{"response_mode" => %{"value" => mode}}})
       when mode in ["direct_post", "post"],
       do: mode

  defp preferred_response_mode(_user), do: nil

  # TODO implement URI generation in boruta_auth
  defp credential_offer_uri(credential_offer) do
    "#{credential_offer.redirect_uri}?credential_offer=#{credential_offer |> Map.from_struct() |> Map.take([:credential_configuration_ids, :client_id, :credential_issuer, :grants]) |> Jason.encode!() |> URI.encode_www_form()}"
  end
end
