defmodule BorutaAdminWeb.UpstreamController do
  use BorutaAdminWeb, :controller

  import Ecto.Query, only: [from: 2]

  import BorutaAdminWeb.Authorization,
    only: [
      authorize: 2
    ]

  alias BorutaGateway.ConfigurationLoader
  alias BorutaGateway.Upstreams
  alias BorutaGateway.Upstreams.Upstream

  plug :authorize, ["upstreams:manage:all"]

  action_fallback BorutaAdminWeb.FallbackController

  def index(conn, _params) do
    upstreams = Upstreams.list_upstreams()
    render(conn, "index.json", upstreams: upstreams)
  end

  def node_list(conn, _params) do
    nodes =
      [node() | Node.list()]
      |> Enum.map(fn node -> :rpc.call(node, ConfigurationLoader, :node_name, []) end)
      |> Enum.uniq()

    render(conn, "node_list.json", nodes: nodes)
  end

  def oauth_clients(conn, _params) do
    clients =
      from(client in Boruta.Ecto.Client,
        where: "authorization_code" in client.supported_grant_types,
        order_by: [asc: client.name, asc: client.id],
        select: %{id: client.id, name: client.name}
      )
      |> BorutaAuth.Repo.all()

    json(conn, %{data: clients})
  end

  def show(conn, %{"id" => id}) do
    upstream = Upstreams.get_upstream!(id)
    render(conn, "show.json", upstream: upstream)
  end

  def create(conn, %{"upstream" => upstream_params}) do
    upstream_params = normalize_openapi_upload(upstream_params)

    with {:ok, %Upstream{} = upstream} <- Upstreams.create_upstream(upstream_params) do
      conn
      |> put_status(:created)
      |> put_resp_header("location", Routes.admin_upstream_path(conn, :show, upstream))
      |> render("show.json", upstream: upstream)
    end
  end

  def update(conn, %{"id" => id, "upstream" => upstream_params}) do
    upstream = Upstreams.get_upstream!(id)
    upstream_params = normalize_openapi_upload(upstream_params)

    with {:ok, %Upstream{} = upstream} <- Upstreams.update_upstream(upstream, upstream_params) do
      render(conn, "show.json", upstream: upstream)
    end
  end

  def delete(conn, %{"id" => id}) do
    upstream = Upstreams.get_upstream!(id)

    with {:ok, %Upstream{}} <- Upstreams.delete_upstream(upstream) do
      send_resp(conn, :no_content, "")
    end
  end

  defp normalize_openapi_upload(%{"openapi_spec" => %Plug.Upload{path: path}} = params) do
    Map.put(params, "openapi_spec", File.read!(path))
  end

  defp normalize_openapi_upload(%{"openapi_spec_file" => %Plug.Upload{path: path}} = params) do
    params
    |> Map.delete("openapi_spec_file")
    |> Map.put("openapi_spec", File.read!(path))
  end

  defp normalize_openapi_upload(params), do: params
end
