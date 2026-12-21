defmodule BorutaGateway.MnesiaSetup do
  @moduledoc false

  alias BorutaGateway.MnesiaRepo, as: Repo
  alias BorutaGateway.ServiceRegistry.Record
  alias BorutaGateway.Upstreams.Upstream
  alias Ecto.Adapters.Mnesia.Migrator
  alias Ecto.Adapters.Mnesia.Source

  def setup do
    case Repo.__adapter__().storage_up(Repo.config()) do
      :ok -> :ok
      {:error, :already_up} -> :ok
      error -> raise "could not create gateway Mnesia storage: #{inspect(error)}"
    end

    schemas = [
      Record,
      Upstream
    ]

    migrations =
      Migrator.compile(
        schemas: schemas,
        default_copy: :disc
      )

    {:ok, _, _} =
      Migrator.with_repo(Repo, fn repo ->
        migrate_upstream_oauth_code_settings()
        Migrator.run(repo, migrations, sync: true)
      end)

    Enum.each(schemas, &check_table_shape!/1)

    :ok
  end

  def with_repo(fun) do
    Migrator.with_repo(Repo, fun)
  end

  defp migrate_upstream_oauth_code_settings do
    %{table: table, attributes: attributes} = Source.new(%{schema: Upstream})
    old_attributes = attributes -- [:oauth_session_client_id, :oauth_session_redirect_uri]

    if table in :mnesia.system_info(:tables) and
         :mnesia.table_info(table, :attributes) == old_attributes do
      {:atomic, :ok} =
        :mnesia.transform_table(
          table,
          fn record ->
            [name | old_values] = Tuple.to_list(record)
            fields = Map.new(Enum.zip(old_attributes, old_values))
            List.to_tuple([name | Enum.map(attributes, &Map.get(fields, &1))])
          end,
          attributes
        )
    end
  end

  defp check_table_shape!(schema) do
    source = Source.new(%{schema: schema})
    actual = :mnesia.table_info(source.table, :attributes)

    if actual != source.attributes do
      raise "Mnesia table #{source.table} does not match the gateway schema; migrate its data before starting this version"
    end
  end
end
