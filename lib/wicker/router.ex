defmodule Wicker.Router do
  @moduledoc """
  Las rutas de la API compatible con OpenAI. Cada entrada (puerto) monta este
  router con su nivel en las opciones.

  Con `clientes` (RF-01), toda ruta pide una llave Bearer conocida; si no, 401 sin tocar
  llama-swap. El nivel de la petición es el menor entre el del cliente y el de la entrada:
  el puerto es un techo, así que una llave alta que entra por la entrada baja va como baja.
  Sin `clientes`, el nivel lo da solo la entrada (RF-00).

  Topes, lista blanca, relevos y espera máxima van por nivel (`niveles`), no por entrada.

  `doll` es la URL del servicio de Doll para los clientes con floppy (`Wicker.Floppy`); sin ella,
  esos clientes reciben 503.
  """
  use Plug.Router, copy_opts_to_assign: :wicker

  alias Wicker.{Clientes, Turno}

  plug :identificar
  plug :match
  plug :dispatch

  @sin_restriccion %{tope: nil, modelos: nil, espera_max: nil, relevo: nil}

  @impl true
  def init(opts) do
    %{nivel: _, llama_swap: _, registro: _} =
      Map.merge(
        %{
          turno: Wicker.Turno,
          finch: Wicker.Finch,
          tareas: Wicker.Tareas,
          cuota: Wicker.Cuota,
          llave: nil,
          clientes: nil,
          niveles: %{},
          doll: nil,
          # Menos que los 125 s de Cloudflare y más que la espera en fila (ver `Wicker.Proxy`).
          latido: 90_000
        },
        Map.new(opts)
      )
  end

  post("/v1/chat/completions", do: Wicker.Proxy.completar(conn, conn.assigns.wicker))

  # Listar modelos no ocupa la GPU: no pide turno.
  get("/v1/models", do: Wicker.Proxy.modelos(conn, conn.assigns.wicker))

  match(_, do: Wicker.Proxy.error(conn, 404, "Wicker no atiende esta ruta"))

  defp identificar(conn, _) do
    o = conn.assigns.wicker

    case cliente(conn, o.clientes) do
      :desconocido ->
        conn
        |> put_resp_header("www-authenticate", "Bearer")
        |> Wicker.Proxy.error(401, "llave desconocida")
        |> halt()

      cliente ->
        nivel = if cliente, do: mas_bajo(cliente.nivel, o.nivel), else: o.nivel
        restricciones = Map.merge(@sin_restriccion, o.niveles[nivel] || %{})
        o = o |> Map.merge(restricciones) |> Map.merge(%{nivel: nivel, cliente: cliente})
        assign(conn, :wicker, o)
    end
  end

  defp cliente(_conn, nil), do: nil

  defp cliente(conn, clientes) do
    with ["Bearer " <> llave] <- get_req_header(conn, "authorization"),
         %{} = c <- Clientes.buscar(clientes, llave) do
      c
    else
      _ -> :desconocido
    end
  end

  defp mas_bajo(a, b) do
    orden = Turno.niveles()
    Enum.max_by([a, b], fn n -> Enum.find_index(orden, &(&1 == n)) end)
  end
end
