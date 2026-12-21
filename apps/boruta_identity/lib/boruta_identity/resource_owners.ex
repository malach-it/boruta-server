defmodule BorutaIdentity.ResourceOwners do
  @moduledoc false

  @behaviour Boruta.Oauth.ResourceOwners

  use BorutaIdentityWeb, :controller

  alias Boruta.Oauth.ResourceOwner
  alias Boruta.Oauth.Scope
  alias BorutaIdentity.Accounts
  alias BorutaIdentity.Accounts.Machine
  alias BorutaIdentity.Accounts.Role
  alias BorutaIdentity.Accounts.User
  alias BorutaIdentity.Accounts.VerifiableCredentials
  alias BorutaIdentity.Accounts.VerifiablePresentations
  alias BorutaIdentity.IdentityProviders.Backend
  alias BorutaIdentity.Organizations.Organization

  @impl Boruta.Oauth.ResourceOwners
  def get_by(username: username) do
    backend = Backend.default!()

    with {:ok, impl_user} <-
           apply(Backend.implementation(backend), :get_user, [backend, %{email: username}]),
         %User{id: id, username: email, last_login_at: last_login_at, blocked: blocked} <-
           apply(Backend.implementation(backend), :domain_user!, [impl_user, backend]) do
      {:ok,
       %ResourceOwner{
         sub: id,
         username: email,
         last_login_at: last_login_at,
         # TODO find out why the impl user in extra_claims
         extra_claims: %{user: impl_user},
         blocked: blocked
       }}
    else
      _ ->
        {:error, "Invalid username or password."}
    end
  end

  # public client or machine resource owner
  def get_by(sub: "did:" <> _key = sub, scope: _scope), do: {:ok, %ResourceOwner{sub: sub}}

  def get_by(sub: sub, scope: scope) when is_binary(sub) do
    case Ecto.UUID.cast(sub) do
      {:ok, _uuid} ->
        get_user_by_sub(sub, scope)

      :error ->
        {:error, "Invalid username or password."}
    end
  end

  def get_by(id_token: id_token, scope: scope) do
    case Machine.domain_user!(%ResourceOwner{sub: id_token}, Backend.default!()) do
      {:ok,
       %User{
         id: id,
         username: username,
         last_login_at: last_login_at,
         blocked: blocked,
         federated_metadata: federated_metadata
       } = user} ->
        {:ok,
         %ResourceOwner{
           sub: id,
           username: username,
           last_login_at: last_login_at,
           blocked: blocked,
           extra_claims: extra_claims(user, scope, federated_metadata),
           authorization_details: VerifiableCredentials.authorization_details(user, scope),
           credential_configuration: VerifiableCredentials.credential_configuration(user),
           presentation_configuration: VerifiablePresentations.presentation_configuration(user)
         }}

      _ ->
        {:error, "Invalid username or password."}
    end
  end

  def get_by(_), do: {:error, "Invalid username or password."}

  defp get_user_by_sub(sub, scope) do
    case Accounts.get_user(sub) do
      %User{
        id: id,
        username: email,
        last_login_at: last_login_at,
        blocked: blocked,
        federated_metadata: federated_metadata
      } = user ->
        {:ok,
         %ResourceOwner{
           sub: id,
           username: email,
           last_login_at: last_login_at,
           blocked: blocked,
           extra_claims: extra_claims(user, scope, federated_metadata),
           authorization_details: VerifiableCredentials.authorization_details(user, scope),
           credential_configuration: VerifiableCredentials.credential_configuration(user),
           presentation_configuration: VerifiablePresentations.presentation_configuration(user)
         }}

      _ ->
        {:error, "Invalid username or password."}
    end
  end

  @impl Boruta.Oauth.ResourceOwners
  def check_password(%ResourceOwner{extra_claims: extra_claims}, password) do
    backend = Backend.default!()

    case apply(
           Backend.implementation(backend),
           :check_user_against,
           [backend, extra_claims[:user], %{password: password}]
         ) do
      {:ok, _user} ->
        :ok

      _ ->
        {:error, "Invalid username or password."}
    end
  end

  @impl Boruta.Oauth.ResourceOwners
  def authorized_scopes(%ResourceOwner{sub: "did:" <> _key}), do: []

  def authorized_scopes(%ResourceOwner{sub: sub}) when not is_nil(sub) do
    Accounts.get_user_scopes(sub) ++
      Enum.flat_map(Accounts.get_user_roles(sub), fn %{scopes: scopes} -> scopes end)
  end

  def authorized_scopes(_), do: []

  @impl Boruta.Oauth.ResourceOwners
  def claims(%ResourceOwner{sub: "did:" <> _key}, _scope), do: %{}

  def claims(%ResourceOwner{sub: sub}, scope) do
    case Accounts.get_user(sub) do
      %User{} = user ->
        scope
        |> Scope.split()
        |> Enum.reduce(%{}, fn scope, acc -> merge_claims(scope, acc, user, sub) end)
        |> Map.put("scope", scope)

      _ ->
        %{}
    end
  end

  @spec metadata(user :: User.t(), scope :: String.t()) :: metadata :: map()
  def metadata(user, scope) do
    user.metadata
    |> metadata_defaults(user.backend)
    |> User.metadata_filter(user.backend)
    |> metadata_scope_filter(scope, user.backend)
    |> Enum.into(%{})
    |> Map.put("email", user.username)
  end

  defp metadata_defaults(metadata, %Backend{metadata_fields: fields}) do
    Enum.reduce(fields, metadata, fn field, acc ->
      case field do
        %{"attribute_name" => name, "default_value" => default_value}
        when not is_nil(default_value) and default_value != "" ->
          case Map.get(acc, name) do
            nil ->
              Map.put(acc, name, %{"value" => default_value, "status" => "valid"})

            %{"value" => nil} ->
              Map.put(acc, name, %{"value" => default_value, "status" => "valid"})

            %{"value" => ""} ->
              Map.put(acc, name, %{"value" => default_value, "status" => "valid"})

            _ ->
              acc
          end

        _ ->
          acc
      end
    end)
  end

  def extra_claims(%User{id: nil} = user, _scope) do
    credential_claim_defaults(%{}, VerifiableCredentials.credential_configuration(user))
  end

  def extra_claims(%User{} = user, scope) do
    extra_claims(user, scope, user.federated_metadata)
  end

  defp extra_claims(user, scope, federated_metadata) do
    metadata(user, scope)
    |> Map.merge(federated_metadata)
    |> credential_claim_defaults(VerifiableCredentials.credential_configuration(user))
  end

  defp credential_claim_defaults(metadata, configuration) do
    Enum.reduce(configuration, metadata, fn {_identifier, credential}, metadata ->
      Enum.reduce(credential.claims, metadata, &credential_claim_default/2)
    end)
  end

  defp credential_claim_default(%{"claims" => [_ | _] = claims}, metadata),
    do: Enum.reduce(claims, metadata, &credential_claim_default/2)

  defp credential_claim_default(%{"items" => [_ | _] = items}, metadata),
    do: Enum.reduce(items, metadata, &credential_claim_default/2)

  defp credential_claim_default(%{"pointer" => pointer, "default_value" => default}, metadata)
       when is_binary(pointer) and not is_nil(default) and default != "" do
    put_claim_default(metadata, String.split(pointer, "."), default)
  end

  defp credential_claim_default(_claim, metadata), do: metadata

  defp put_claim_default(metadata, [key], default) do
    case Map.get(metadata, key) do
      value when is_nil(value) or value == "" ->
        Map.put(metadata, key, %{"value" => default, "status" => "valid"})

      %{"value" => value} when is_nil(value) or value == "" ->
        Map.put(metadata, key, %{"value" => default, "status" => "valid"})

      _ ->
        metadata
    end
  end

  defp put_claim_default(metadata, [key | rest], default) do
    case Map.get(metadata, key) do
      nil -> Map.put(metadata, key, put_claim_default(%{}, rest, default))
      value when is_map(value) -> Map.put(metadata, key, put_claim_default(value, rest, default))
      _ -> metadata
    end
  end

  defp merge_claims(
         "email",
         acc,
         %User{
           username: username,
           confirmed_at: confirmed_at
         },
         _sub
       ) do
    Map.merge(acc, %{
      "email" => username,
      "email_verified" => !!confirmed_at
    })
  end

  defp merge_claims("profile", acc, _user, sub) do
    roles = Accounts.get_user_roles(sub)
    organizations = Accounts.get_user_organizations(sub)

    acc
    |> Map.put(
      "organizations",
      Enum.map(organizations, fn %Organization{} = organization ->
        Map.from_struct(organization)
        |> Map.take([:id, :name, :label])
        |> Enum.map(fn {key, value} -> {Atom.to_string(key), value} end)
        |> Enum.into(%{})
      end)
    )
    |> Map.put("roles", Enum.map(roles, fn %Role{name: name} -> name end))
  end

  defp merge_claims(_, acc, _user, _sub), do: acc

  defp metadata_scope_filter(metadata, request_scope, %Backend{metadata_fields: metadata_fields}) do
    Enum.filter(metadata, fn {key, _value} ->
      # does backend metadata fields configuration allows current field according to scope ?
      Enum.reduce(metadata_fields, true, fn
        %{"attribute_name" => ^key, "scopes" => scopes}, acc ->
          case scopes do
            nil ->
              acc && true

            scopes ->
              request_scopes = Scope.split(request_scope)
              Enum.empty?(scopes -- request_scopes)
          end

        _, acc ->
          acc && true
      end)
    end)
    |> Enum.into(%{})
  end
end
