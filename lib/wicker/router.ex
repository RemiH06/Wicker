defmodule Wicker.Router do
  @moduledoc """
  Las rutas de la API compatible con OpenAI. Cada entrada (puerto) monta este
  router con su nivel en las opciones.
  """
  use Plug.Router, copy_opts_to_assign: :wicker

  plug :match
  plug :dispatch

  @impl true
  def init(opts) do
    %{nivel: _, llama_swap: _, registro: _} =
      Map.merge(
        %{
          turno: Wicker.Turno,
          finch: Wicker.Finch,
          tareas: Wicker.Tareas,
          llave: nil,
          tope: nil,
          modelos: nil,
          espera_max: nil
        },
        Map.new(opts)
      )
  end

  post("/v1/chat/completions", do: Wicker.Proxy.completar(conn, conn.assigns.wicker))

  # Listar modelos no ocupa la GPU: no pide turno.
  get("/v1/models", do: Wicker.Proxy.modelos(conn, conn.assigns.wicker))

  match(_, do: Wicker.Proxy.error(conn, 404, "Wicker no atiende esta ruta"))
end
