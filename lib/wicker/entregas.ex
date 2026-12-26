defmodule Wicker.Entregas do
  @moduledoc """
  Órdenes de entrega (iteración 4d): un cliente que todavía no existe, apartado para un correo.
  La llave se genera en la primera visita de ese correo a la página de entrega (`Wicker.Entrega`),
  se muestra una vez y la orden se borra: la llave nunca está guardada en claro en ningún lado.

  Una orden trae lo mismo que `Clientes.crear/2` (`nombre`, `nivel`, cuotas y `floppy`) más `correo`
  y, si el cliente pasa por una app de Access con token de servicio, `access_id` y `access_secreto`
  para dárselos. Ese secreto vive en el archivo (600) solo hasta la entrega o la caducidad.

  Caduca a las 72 h (`caducidad_s`). Un correo tiene a lo más una orden pendiente y un nombre
  también; el nombre se valida contra los clientes al crear la orden y otra vez al entregar.

  El archivo va junto al de clientes y se escribe igual (temporal, 600, `rename`).
  """
  use GenServer
  require Logger

  alias Wicker.Clientes

  # Lo que pasa al cliente. Si aquí falta un campo de `Clientes`, la orden que lo traiga se rechaza:
  # perder un `floppy` en silencio daría una llave de chat libre.
  @cliente ~w(nombre nivel por_minuto fichas_dia floppy)
  @campos ~w(correo access_id access_secreto) ++ @cliente
  @correo ~r/\A[^@\s]+@[^@\s]+\.[^@\s]+\z/
  # Lo que Cloudflare da como id y secreto de un token de servicio: sin espacios ni comillas.
  @token ~r/\A[A-Za-z0-9._~+\/=-]{1,200}\z/

  def start_link(opts) do
    {nombre, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: nombre)
  end

  @doc "Aparta un cliente para un correo. `{:ok, orden}` sin secretos, o `{:error, mensaje}`."
  def crear(server, datos), do: GenServer.call(server, {:crear, datos})

  @doc "Las pendientes sin secretos, por nombre."
  def listar(server), do: GenServer.call(server, :listar)

  @doc "La orden pendiente de un correo, sin secretos, o nil."
  def pendiente(server, correo), do: GenServer.call(server, {:pendiente, correo})

  def cancelar(server, nombre), do: GenServer.call(server, {:cancelar, nombre})

  @doc """
  Crea el cliente del correo y borra su orden. `{:ok, llave, orden}` con los secretos de Access,
  `{:error, :no_hay}` o `{:error, mensaje}` si el cliente ya no se puede crear.
  """
  def entregar(server, correo), do: GenServer.call(server, {:entregar, correo})

  @impl true
  def init(opts) do
    ruta = Keyword.fetch!(opts, :ruta)

    ordenes =
      case File.read(ruta) do
        {:ok, crudo} -> JSON.decode!(crudo)
        {:error, :enoent} -> []
        {:error, motivo} -> raise "no se pudo leer #{ruta}: #{motivo}"
      end

    unless is_list(ordenes) and Enum.all?(ordenes, &match?(%{"correo" => _, "creada" => _}, &1)),
      do: raise("#{ruta} no es una lista de órdenes")

    {:ok,
     %{
       ruta: ruta,
       ordenes: ordenes,
       clientes: Keyword.fetch!(opts, :clientes),
       caducidad_s: Keyword.get(opts, :caducidad_s, 72 * 3600),
       ahora: Keyword.get(opts, :ahora, fn -> System.system_time(:second) end)
     }}
  end

  @impl true
  def handle_call(pedido, from, s) do
    vigentes = Enum.filter(s.ordenes, &(&1["creada"] + s.caducidad_s > s.ahora.()))

    # Las vencidas se borran del archivo en la primera operación después de vencer.
    s =
      if length(vigentes) == length(s.ordenes) do
        s
      else
        case escribir(s, vigentes) do
          {:ok, s} ->
            s

          {:error, m} ->
            Logger.warning(m)
            %{s | ordenes: vigentes}
        end
      end

    atender(pedido, from, s)
  end

  defp atender({:crear, datos}, _from, s) when is_map(datos) do
    datos = Map.reject(datos, fn {_, v} -> is_nil(v) end)
    correo = if is_binary(datos["correo"]), do: String.downcase(String.trim(datos["correo"]))

    error =
      cond do
        Map.keys(datos) -- @campos != [] ->
          "campos desconocidos #{inspect(Map.keys(datos) -- @campos)}"

        not (is_binary(correo) and correo =~ @correo) ->
          "correo inválido"

        Enum.any?(s.ordenes, &(&1["correo"] == correo)) ->
          "#{correo} ya tiene una entrega pendiente"

        Enum.any?(s.ordenes, &(&1["nombre"] == datos["nombre"])) ->
          "ya hay una entrega para #{datos["nombre"]}"

        Map.has_key?(datos, "access_id") != Map.has_key?(datos, "access_secreto") ->
          "access_id y access_secreto van juntos"

        not Enum.all?(
          ~w(access_id access_secreto),
          &(not Map.has_key?(datos, &1) or token?(datos[&1]))
        ) ->
          "token de Access con caracteres raros"

        true ->
          nil
      end

    with nil <- error,
         :ok <- Clientes.revisar(s.clientes, Map.take(datos, @cliente)),
         orden = Map.merge(datos, %{"correo" => correo, "creada" => s.ahora.()}),
         {:ok, s} <- escribir(s, [orden | s.ordenes]) do
      {:reply, {:ok, publica(orden, s)}, s}
    else
      {:error, m} -> {:reply, {:error, m}, s}
      m -> {:reply, {:error, m}, s}
    end
  end

  defp atender(:listar, _from, s),
    do: {:reply, s.ordenes |> Enum.map(&publica(&1, s)) |> Enum.sort_by(& &1.nombre), s}

  defp atender({:pendiente, correo}, _from, s) do
    orden = Enum.find(s.ordenes, &(&1["correo"] == correo))
    {:reply, orden && publica(orden, s), s}
  end

  defp atender({:cancelar, nombre}, _from, s) do
    case Enum.split_with(s.ordenes, &(&1["nombre"] == nombre)) do
      {[], _} ->
        {:reply, {:error, :no_existe}, s}

      {_, resto} ->
        case escribir(s, resto) do
          {:ok, s} -> {:reply, :ok, s}
          error -> {:reply, error, s}
        end
    end
  end

  defp atender({:entregar, correo}, _from, s) do
    case Enum.split_with(s.ordenes, &(&1["correo"] == correo)) do
      {[], _} ->
        {:reply, {:error, :no_hay}, s}

      {[orden], resto} ->
        # Primero el cliente: si el archivo de órdenes no se pudiera reescribir, la orden revive
        # al reiniciar pero ya no entrega (el nombre está tomado). Falla cerrado.
        case Clientes.crear(s.clientes, Map.take(orden, @cliente)) do
          {:ok, llave, cliente} ->
            s =
              case escribir(s, resto) do
                {:ok, s} ->
                  s

                {:error, m} ->
                  Logger.warning(m)
                  %{s | ordenes: resto}
              end

            Logger.info("entrega hecha: #{cliente.nombre}")
            {:reply, {:ok, llave, Map.merge(orden, %{"nivel" => cliente.nivel})}, s}

          {:error, m} ->
            {:reply, {:error, m}, s}
        end
    end
  end

  defp atender(_otro, _from, s), do: {:reply, {:error, "se esperaba un objeto JSON"}, s}

  defp token?(v), do: is_binary(v) and v =~ @token

  defp publica(o, s) do
    %{
      correo: o["correo"],
      nombre: o["nombre"],
      nivel: o["nivel"],
      por_minuto: o["por_minuto"],
      fichas_dia: o["fichas_dia"],
      floppy: o["floppy"],
      con_access: Map.has_key?(o, "access_id"),
      caduca: o["creada"] + s.caducidad_s
    }
  end

  defp escribir(s, ordenes) do
    temporal = s.ruta <> ".tmp"

    # El 600 va antes del contenido: el archivo puede llevar secretos de Access.
    with :ok <- File.write(temporal, ""),
         :ok <- File.chmod(temporal, 0o600),
         :ok <- File.write(temporal, JSON.encode!(ordenes)),
         :ok <- File.rename(temporal, s.ruta) do
      {:ok, %{s | ordenes: ordenes}}
    else
      {:error, motivo} -> {:error, "no se pudo escribir el archivo de entregas: #{motivo}"}
    end
  end
end
