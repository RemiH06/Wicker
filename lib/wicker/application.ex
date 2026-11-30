defmodule Wicker.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    comun = Application.get_all_env(:wicker) |> Keyword.take([:llama_swap, :llave, :registro])

    topes = Application.get_env(:wicker, :topes, [])
    modelos = Application.get_env(:wicker, :modelos, [])
    esperas = Application.get_env(:wicker, :esperas_ms, [])

    entradas =
      for {nivel, puerto} <- Application.fetch_env!(:wicker, :entradas) do
        opts =
          [nivel: nivel, tope: topes[nivel], modelos: modelos[nivel], espera_max: esperas[nivel]] ++
            comun

        Supervisor.child_spec(
          {Bandit, plug: {Wicker.Router, opts}, port: puerto},
          id: {:entrada, nivel}
        )
      end

    children =
      [
        {Wicker.Turno, gracia: Application.fetch_env!(:wicker, :gracia_ms)},
        {Finch, name: Wicker.Finch},
        {Task.Supervisor, name: Wicker.Tareas}
      ] ++ entradas

    Supervisor.start_link(children, strategy: :one_for_one, name: Wicker.Supervisor)
  end
end
