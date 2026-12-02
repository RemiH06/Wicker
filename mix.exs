defmodule Wicker.MixProject do
  use Mix.Project

  def project do
    [
      app: :wicker,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: if(Mix.env() == :test, do: ["lib", "test/support"], else: ["lib"]),
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger, :public_key],
      mod: {Wicker.Application, []}
    ]
  end

  defp deps do
    [
      {:plug, "~> 1.16"},
      {:bandit, "~> 1.6"},
      {:finch, "~> 0.19"}
    ]
  end
end
