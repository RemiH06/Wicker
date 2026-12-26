defmodule Wicker.Admin do
  @moduledoc """
  Administración para la pestaña de Wicker en el panel de Bakery (iteración 4c): estado en vivo,
  uso por cliente, y alta, cambio y baja de clientes sin reiniciar.

  - `GET /estado`: quién tiene el turno, quién espera por nivel y la marcha de llama-swap.
  - `GET /uso`: los clientes con sus cuotas y lo que gastaron hoy y en 7 días (`Wicker.Uso`).
  - `POST /clientes`: crea uno y devuelve su llave, la única vez que se ve.
  - `PATCH /clientes/:nombre`: cambia `nivel`, `por_minuto`, `fichas_dia` o `floppy`. Null quita la
    cuota o el floppy; sin floppy, la llave vuelve a ser de chat normal.
  - `DELETE /clientes/:nombre`: lo revoca.
  - `GET /entregas`, `POST /entregas`, `DELETE /entregas/:nombre`: órdenes de entrega única
    (`Wicker.Entregas`, iteración 4d). Al crear una no sale llave: la ve el correo de la orden,
    una vez, en la página de entrega.

  Va en su propio puerto, publicado solo en el loopback del host y nunca en el tailnet ni en el
  túnel. Pide su propio Bearer (`WICKER_ADMIN_LLAVE`, de 32 caracteres o más), que no es llave de
  ningún cliente: dentro de Docker el puerto también se alcanza desde la red `wicker`, donde vive
  el Open WebUI de externos. Sin esa variable, el puerto no se abre.
  """
  use Plug.Router, copy_opts_to_assign: :admin

  alias Wicker.{Clientes, Entregas, Proxy, Turno, Uso}

  plug :autorizar
  plug :match
  plug :dispatch

  @limite_cuerpo 10_000

  @impl true
  def init(opts) do
    o =
      Map.merge(
        %{turno: Turno, finch: Wicker.Finch, clientes: nil, entregas: nil, llave_llama: nil},
        Map.new(opts)
      )

    %{llave: llave, llama_swap: _, registro: _} = o

    unless is_binary(llave) and byte_size(llave) >= 32,
      do: raise(ArgumentError, "WICKER_ADMIN_LLAVE debe tener 32 caracteres o más")

    o
  end

  get "/estado" do
    o = conn.assigns.admin
    json(conn, 200, %{turno: Turno.estado(o.turno), horno: horno(o)})
  end

  get "/uso" do
    o = conn.assigns.admin
    clientes = if o.clientes, do: Clientes.listar(o.clientes), else: []
    json(conn, 200, %{clientes: clientes, uso: Uso.resumen(o.registro)})
  end

  post "/clientes" do
    con_clientes(conn, fn conn, cs ->
      con_cuerpo(conn, fn conn, datos ->
        case Clientes.crear(cs, datos) do
          {:ok, llave, c} -> json(conn, 201, %{llave: llave, cliente: c})
          {:error, mensaje} -> Proxy.error(conn, 422, mensaje)
        end
      end)
    end)
  end

  patch "/clientes/:nombre" do
    con_clientes(conn, fn conn, cs ->
      con_cuerpo(conn, fn conn, cambios ->
        case Clientes.cambiar(cs, nombre, cambios) do
          {:ok, c} -> json(conn, 200, %{cliente: c})
          {:error, :no_existe} -> Proxy.error(conn, 404, "no existe el cliente #{nombre}")
          {:error, mensaje} -> Proxy.error(conn, 422, mensaje)
        end
      end)
    end)
  end

  delete "/clientes/:nombre" do
    con_clientes(conn, fn conn, cs ->
      case Clientes.revocar(cs, nombre) do
        :ok -> json(conn, 200, %{revocado: nombre})
        {:error, :no_existe} -> Proxy.error(conn, 404, "no existe el cliente #{nombre}")
        {:error, mensaje} -> Proxy.error(conn, 422, mensaje)
      end
    end)
  end

  get "/entregas" do
    o = conn.assigns.admin
    json(conn, 200, %{entregas: if(o.entregas, do: Entregas.listar(o.entregas), else: [])})
  end

  post "/entregas" do
    con_entregas(conn, fn conn, es ->
      con_cuerpo(conn, fn conn, datos ->
        case Entregas.crear(es, datos) do
          {:ok, orden} -> json(conn, 201, %{entrega: orden})
          {:error, mensaje} -> Proxy.error(conn, 422, mensaje)
        end
      end)
    end)
  end

  delete "/entregas/:nombre" do
    con_entregas(conn, fn conn, es ->
      case Entregas.cancelar(es, nombre) do
        :ok -> json(conn, 200, %{cancelada: nombre})
        {:error, :no_existe} -> Proxy.error(conn, 404, "no hay entrega para #{nombre}")
        {:error, mensaje} -> Proxy.error(conn, 422, mensaje)
      end
    end)
  end

  match(_, do: Proxy.error(conn, 404, "no existe"))

  defp autorizar(conn, _) do
    esperada = "Bearer " <> conn.assigns.admin.llave

    case get_req_header(conn, "authorization") do
      [dada] when is_binary(dada) ->
        if Plug.Crypto.secure_compare(dada, esperada), do: conn, else: no_autorizado(conn)

      _ ->
        no_autorizado(conn)
    end
  end

  defp no_autorizado(conn), do: conn |> Proxy.error(401, "llave de administración") |> halt()

  defp con_clientes(conn, fun) do
    case conn.assigns.admin.clientes do
      nil -> Proxy.error(conn, 409, "Wicker corre sin clientes (WICKER_CLIENTES)")
      cs -> fun.(conn, cs)
    end
  end

  defp con_entregas(conn, fun) do
    case conn.assigns.admin.entregas do
      nil -> Proxy.error(conn, 409, "Wicker corre sin clientes (WICKER_CLIENTES)")
      es -> fun.(conn, es)
    end
  end

  defp con_cuerpo(conn, fun) do
    case read_body(conn, length: @limite_cuerpo) do
      {:ok, cuerpo, conn} ->
        case JSON.decode(cuerpo) do
          {:ok, %{} = datos} -> fun.(conn, datos)
          _ -> Proxy.error(conn, 400, "se esperaba un objeto JSON")
        end

      {:more, _, conn} ->
        Proxy.error(conn, 413, "cuerpo demasiado grande")

      {:error, _} ->
        Proxy.error(conn, 400, "no se pudo leer el cuerpo")
    end
  end

  # La marcha y lo cargado, o el porqué de no saberlo; el estado del turno sale aunque falle.
  defp horno(o) do
    cabeceras = if o.llave_llama, do: [{"authorization", "Bearer " <> o.llave_llama}], else: []

    with {:ok, perfiles} <- Proxy.consultar("/api/profiles", cabeceras, o),
         {:ok, corriendo} <- Proxy.consultar("/running", cabeceras, o) do
      %{
        marcha: perfiles["active"],
        cargados: for(m <- corriendo["running"] || [], do: m["model"])
      }
    else
      {:rechazo, _, _, mensaje, _} -> %{error: mensaje}
    end
  end

  defp json(conn, status, datos) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(status, JSON.encode!(datos))
  end
end
