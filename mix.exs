defmodule BuildAgent.MixProject do
  use Mix.Project

  def project do
    [
      app: :build_agent,
      version: "1.1.26",
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      releases: releases()
    ]
  end

  defp releases do
    [
      build_agent: [
        applications: [runtime_tools: :permanent]
      ]
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {BuildAgent.Application, []}
    ]
  end

  defp deps do
    [
      # B-2827: the fleet quality gate runner (scripts/quality.sh +
      # BuildAgent.Steps.* execute through it).
      {:ops_center_runtime, github: "kittyfromouterspace/opscenter-runtime", ref: "ecb9807"},
      # B-135: bandit/plug removed — the build_agent is a pull-mode worker with
      # no HTTP surface (the vestigial loopback /health + 410'd /builds listener
      # was a boot-order hazard ahead of the QueuePoller).
      {:jason, "~> 1.4"},
      {:req, "~> 0.5"},
      {:yaml_elixir, "~> 2.11"},
      {:libcluster, "~> 3.5"},
      {:postgrex, "~> 0.19"},
      # Boot-time sealed-secret bundle: pulls build_agent's secrets
      # (DATABASE_URL, tokens, deploy key) from OpsCenter at VM start and
      # applies the Erlang distribution cookie pre-cluster (off-disk), so
      # build_agent can be a reconciler-managed VM like any other project.
      {:bypass, "~> 2.1", only: :test}
    ]
  end
end
