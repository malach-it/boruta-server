defmodule BorutaGateway.Repo.Migrations.AddOauthCodeSessionSettingsToUpstreams do
  use Ecto.Migration

  def change do
    alter table(:upstreams) do
      add(:oauth_session_client_id, :uuid)
      add(:oauth_session_redirect_uri, :string)
    end
  end
end
