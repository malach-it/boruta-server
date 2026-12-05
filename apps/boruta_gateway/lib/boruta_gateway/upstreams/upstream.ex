defmodule BorutaGateway.Upstreams.Upstream do
  @moduledoc false

  @required_scopes_schema %{
    "type" => "object",
    "patternProperties" => %{
      "(GET|POST|PUT|HEAD|OPTIONS|PATCH|DELETE|\\*)" => %{
        "type" => "array",
        "items" => %{
          "type" => "string",
          "pattern" => ".+"
        },
        "minItems" => 1
      }
    },
    "additionalProperties" => false
  }

  use Ecto.Schema
  import Ecto.Changeset
  alias BorutaAuth.GatewaySession

  @code_flows GatewaySession.code_flows()
  @cookie_flows ["implicit", "verifiable_presentation", "wallet_initiated_presentation"]
  @authorization_types ["oauth_bearer", "oauth_session", "oauth_server_session", "http_basic"]

  import Boruta.Config,
    only: [
      token_generator: 0
    ]

  @type t :: %__MODULE__{
          node_name: String.t(),
          virtual_host: String.t() | nil,
          scheme: String.t(),
          host: String.t(),
          port: integer(),
          uris: list(String.t()),
          required_scopes: map(),
          strip_uri: boolean(),
          authorize: boolean(),
          authorization_type: String.t(),
          oauth_session_flow: String.t(),
          oauth_session_wallet_uri: String.t() | nil,
          oauth_session_client_id: String.t() | nil,
          oauth_session_redirect_uri: String.t() | nil,
          forward_basic_auth_token: boolean(),
          error_content_type: String.t() | nil,
          forbidden_response: String.t() | nil,
          unauthorized_response: String.t() | nil,
          mtls_enabled: boolean(),
          rate_limit_enabled: boolean(),
          rate_limit_count: integer(),
          rate_limit_time_unit: String.t(),
          rate_limit_penality: integer(),
          rate_limit_timeout: integer(),
          rate_limit_memory_length: integer(),
          noise_cancelling_enabled: boolean(),
          noise_cancelling_model: binary() | nil,
          inserted_at: DateTime.t(),
          updated_at: DateTime.t()
        }

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "upstreams" do
    field(:node_name, :string, default: "global")
    field(:virtual_host, :string)
    field(:scheme, :string)
    field(:host, :string)
    field(:port, :integer)
    field(:uris, {:array, :string}, default: [])
    field(:required_scopes, :map, default: %{})
    field(:strip_uri, :boolean, default: false)
    field(:authorize, :boolean, default: false)
    field(:authorization_type, :string, default: "oauth_bearer")
    field(:oauth_session_flow, :string, default: "verifiable_presentation")
    field(:oauth_session_wallet_uri, :string)
    field(:oauth_session_client_id, Ecto.UUID)
    field(:oauth_session_redirect_uri, :string)
    field(:forward_basic_auth_token, :boolean, default: false)
    field(:error_content_type, :string, default: "application/json")
    field(:forbidden_response, :string)
    field(:unauthorized_response, :string)
    field(:forwarded_token_signature_alg, :string)
    field(:forwarded_token_secret, :string)
    field(:forwarded_token_public_key, :string)
    field(:forwarded_token_private_key, :string)
    field(:mtls_enabled, :boolean, default: false)
    field(:rate_limit_enabled, :boolean, default: false)
    field(:rate_limit_count, :integer, default: 10)
    field(:rate_limit_time_unit, :string, default: "second")
    field(:rate_limit_penality, :integer, default: 500)
    field(:rate_limit_timeout, :integer, default: 5_000)
    field(:rate_limit_memory_length, :integer, default: 50)
    field(:noise_cancelling_enabled, :boolean, default: false)
    field(:noise_cancelling_model, :binary)
    field(:openapi_spec, :string, virtual: true)

    timestamps()
  end

  def required_scopes(%__MODULE__{required_scopes: required_scopes}, method) do
    default_scopes = Map.get(required_scopes, "*", [])
    Map.get(required_scopes, method, default_scopes)
  end

  def authorization_type(%__MODULE__{authorization_type: type, oauth_session_flow: flow}) do
    normalize_authorization_type(type, flow)
  end

  defp normalize_authorization_type("oauth_session", flow) when flow in @code_flows,
    do: "oauth_server_session"

  defp normalize_authorization_type(type, _flow), do: type

  @doc false
  def changeset(upstream, attrs) do
    upstream
    |> cast_creation_id(attrs)
    |> cast(attrs, [
      :node_name,
      :virtual_host,
      :scheme,
      :host,
      :port,
      :uris,
      :strip_uri,
      :authorize,
      :authorization_type,
      :oauth_session_flow,
      :oauth_session_wallet_uri,
      :oauth_session_client_id,
      :oauth_session_redirect_uri,
      :forward_basic_auth_token,
      :required_scopes,
      :error_content_type,
      :forwarded_token_signature_alg,
      :forwarded_token_secret,
      :mtls_enabled,
      :rate_limit_enabled,
      :rate_limit_count,
      :rate_limit_time_unit,
      :rate_limit_penality,
      :rate_limit_timeout,
      :rate_limit_memory_length,
      :noise_cancelling_enabled,
      :openapi_spec
    ])
    |> cast(attrs, [:forbidden_response, :unauthorized_response], empty_values: [])
    |> validate_required([:scheme, :host, :port])
    |> validate_inclusion(:scheme, ["http", "https"])
    |> validate_inclusion(:authorization_type, @authorization_types)
    |> validate_required([:oauth_session_flow])
    |> normalize_session_authorization_type()
    |> validate_session_flow()
    |> validate_oauth_code_session()
    |> validate_change(:oauth_session_wallet_uri, fn field, uri ->
      case Boruta.Oauth.Authorization.Resource.validate(uri) do
        :ok -> []
        _ -> [{field, "must be an absolute URI without a fragment"}]
      end
    end)
    |> validate_mtls_configuration()
    |> validate_inclusion(:rate_limit_count, 1..100_000)
    |> validate_inclusion(:rate_limit_time_unit, ["millisecond", "second", "minute"])
    |> validate_inclusion(:rate_limit_penality, 0..600_000)
    |> validate_inclusion(:rate_limit_timeout, 0..600_000)
    |> validate_inclusion(:rate_limit_memory_length, 1..10_000)
    |> configure_noise_cancelling()
    |> unique_constraint([:node_name, :virtual_host, :host, :port, :uris],
      name: :upstreams_node_name_host_port_uris_index
    )
    |> maybe_put_forwarded_token_secret()
    |> maybe_generate_key_pair()
    |> validate_uris()
    |> validate_required_scopes_format()
  end

  defp normalize_session_authorization_type(changeset) do
    type = get_field(changeset, :authorization_type)
    flow = get_field(changeset, :oauth_session_flow)
    put_change(changeset, :authorization_type, normalize_authorization_type(type, flow))
  end

  defp validate_session_flow(changeset) do
    flows =
      case get_field(changeset, :authorization_type) do
        "oauth_server_session" -> @code_flows
        "oauth_session" -> @cookie_flows
        _ -> @cookie_flows ++ @code_flows
      end

    if get_field(changeset, :oauth_session_flow) in flows do
      changeset
    else
      add_error(changeset, :oauth_session_flow, "is invalid for this authorization type")
    end
  end

  defp validate_oauth_code_session(changeset) do
    changeset =
      validate_change(changeset, :oauth_session_redirect_uri, fn field, uri ->
        case URI.new(uri) do
          {:ok,
           %URI{
             scheme: scheme,
             host: host,
             userinfo: nil,
             query: nil,
             fragment: nil,
             path: "/" <> _
           }}
          when scheme in ["http", "https"] and is_binary(host) and host != "" ->
            []

          _ ->
            [
              {field,
               "must be an absolute HTTP or HTTPS callback URI without a query or fragment"}
            ]
        end
      end)

    if get_field(changeset, :authorization_type) == "oauth_server_session" do
      validate_required(changeset, [:oauth_session_client_id, :oauth_session_redirect_uri])
    else
      changeset
    end
  end

  # Bootstrap imports may supply an ID, but updates must retain the identity
  # of the record selected by the caller.
  defp cast_creation_id(%__MODULE__{id: nil} = upstream, attrs) do
    upstream
    |> cast(attrs, [:id])
    |> validate_change(:id, fn :id, id ->
      case Ecto.UUID.cast(id) do
        {:ok, _uuid} -> []
        :error -> [id: "is invalid"]
      end
    end)
  end

  defp cast_creation_id(upstream, _attrs), do: change(upstream)

  defp configure_noise_cancelling(%Ecto.Changeset{valid?: false} = changeset), do: changeset

  defp configure_noise_cancelling(changeset) do
    changeset =
      case fetch_change(changeset, :openapi_spec) do
        {:ok, spec} -> train_noise_cancelling_model(changeset, spec)
        :error -> changeset
      end

    if changeset.valid? && get_field(changeset, :noise_cancelling_enabled) &&
         is_nil(get_field(changeset, :noise_cancelling_model)) do
      add_error(changeset, :openapi_spec, "must be uploaded when noise cancelling is enabled")
    else
      changeset
    end
  end

  defp train_noise_cancelling_model(changeset, spec) do
    with {:ok, document} <- decode_openapi(spec),
         %{"paths" => paths} when is_map(paths) <- document,
         {:ok, model} <- BorutaGateway.PhiNoise.train(Jason.encode!(document)) do
      put_change(changeset, :noise_cancelling_model, BorutaGateway.PhiNoise.export(model))
    else
      _ -> add_error(changeset, :openapi_spec, "must be a valid OpenAPI JSON or YAML document")
    end
  rescue
    error ->
      add_error(
        changeset,
        :openapi_spec,
        "could not train noise model: #{Exception.message(error)}"
      )
  end

  defp decode_openapi(spec) when is_binary(spec) do
    case Jason.decode(spec) do
      {:ok, document} -> {:ok, document}
      {:error, _error} -> YamlElixir.read_from_string(spec)
    end
  end

  defp decode_openapi(_spec), do: {:error, :invalid_openapi}

  defp validate_uris(
         %Ecto.Changeset{
           changes: %{uris: uris}
         } = changeset
       ) do
    case Enum.any?(uris, fn uri -> is_nil(uri) || uri == "" end) do
      true -> add_error(changeset, :uris, "may not be blank")
      false -> changeset
    end
  end

  defp validate_uris(changeset), do: changeset

  defp validate_required_scopes_format(
         %Ecto.Changeset{
           changes: %{required_scopes: required_scopes}
         } = changeset
       ) do
    case ExJsonSchema.Validator.validate(@required_scopes_schema, required_scopes) do
      :ok ->
        changeset

      {:error, errors} ->
        Enum.reduce(errors, changeset, fn {message, path}, changeset ->
          add_error(changeset, :required_scopes, "#{message} at #{path}")
        end)
    end
  end

  defp validate_required_scopes_format(changeset), do: changeset

  defp validate_mtls_configuration(changeset) do
    case {get_field(changeset, :mtls_enabled), get_field(changeset, :scheme)} do
      {true, "https"} -> changeset
      {true, _scheme} -> add_error(changeset, :mtls_enabled, "requires https scheme")
      _ -> changeset
    end
  end

  defp maybe_put_forwarded_token_secret(%Ecto.Changeset{data: data, changes: changes} = changeset) do
    signature_algorithm = get_field(changeset, :forwarded_token_signature_alg)

    if signature_algorithm && String.match?(signature_algorithm, ~r/HS/) do
      case fetch_field(changeset, :forwarded_token_secret) do
        {_, nil} ->
          put_change(
            changeset,
            :forwarded_token_secret,
            token_generator().secret(struct(data, changes))
          )

        {_, _secret} ->
          changeset

        :error ->
          put_change(
            changeset,
            :forwarded_token_secret,
            token_generator().secret(struct(data, changes))
          )
      end
    else
      changeset
    end
  end

  defp maybe_generate_key_pair(changeset) do
    signature_algorithm = get_field(changeset, :forwarded_token_signature_alg)

    if signature_algorithm && String.match?(signature_algorithm, ~r/RS/) do
      case fetch_field(changeset, :forwarded_token_private_key) do
        {_, "" <> _private_key} ->
          changeset

        _ ->
          private_key = JOSE.JWK.generate_key({:rsa, 2048, 65_537})
          public_key = JOSE.JWK.to_public(private_key)

          {_type, public_pem} = JOSE.JWK.to_pem(public_key)
          {_type, private_pem} = JOSE.JWK.to_pem(private_key)

          changeset
          |> put_change(:forwarded_token_public_key, public_pem)
          |> put_change(:forwarded_token_private_key, private_pem)
      end
    else
      changeset
    end
  end
end
