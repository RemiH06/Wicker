defmodule Wicker.MixProject do
  use Mix.Project

  def project do
    [
      app: :wicker,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {Wicker.Application, []}
    ]
  end

  # Plug, Bandit y Finch entran en la iteración 1b, con el proxy que los usa.
  defp deps do
    []
  end
end
