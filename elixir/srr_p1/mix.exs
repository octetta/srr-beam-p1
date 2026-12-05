defmodule SrrP1.MixProject do
  use Mix.Project

  def project do
    [
      app: :srr_p1,
      version: "0.1.0",
      elixir: "~> 1.14",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger]
    ]
  end

  defp deps do
    [
      # Switch to {:srr_wire, "~> 0.1.0"} once published to Hex
      {:srr_wire, github: "octetta/srr_wire"}
    ]
  end
end
