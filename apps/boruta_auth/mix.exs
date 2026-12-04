defmodule BorutaAuth.MixProject do
  use Mix.Project

  def project do
    [
      app: :boruta_auth,
      version: "0.14.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.15",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      mod: {BorutaAuth.Application, []},
      extra_applications: [:logger]
    ]
  end

  defp deps do
    [
      {:boruta,
       git: "https://github.com/malach-it/boruta_auth.git",
       ref: "f2cbc44065862aef79ab72b486939a9b42476093"},
      {:logger_backends, "~> 1.0"},
      {:logger_file_backend, "~> 0.0.13"},
      {:nebulex, "~> 3.0", override: true},
      {:nebulex_distributed, "~> 3.0"},
      {:plug, "~> 1.10"},
      {:quantum, "~> 3.0"}
    ]
  end
end
