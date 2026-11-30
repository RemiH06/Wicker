defmodule Wicker.Proxy do
  @moduledoc """
  Reenvía peticiones a llama-swap tal cual y devuelve la respuesta tal cual (RF-02).

  Cada `chat/completions` la atiende una tarea aparte que pide el turno, habla
  con llama-swap y le pasa los pedazos al proceso de la conexión. Si el cliente
  se va, la tarea sigue drenando la respuesta y suelta el turno solo cuando
  llama-swap terminó: cancelar del lado del cliente no libera al servidor.
  La tarea no está ligada a la conexión, así que eso vale también si Bandit
  mata el proceso de la conexión.
  """
  import Plug.Conn

  alias Wicker.{Registro, Turno}

  @limite_cuerpo 20_000_000
  # Entre pedazos: llama-swap puede tardar minutos en cargar un modelo antes del primero.
  @espera_pedazo :timer.minutes(10)
  # Solo se guarda la respuesta completa (para leer `usage`) si no es SSE y cabe aquí.
  @limite_respuesta 1_000_000
  @claves_tope ~w(max_tokens max_completion_tokens n_predict)
  @no_reenviar ~w(content-length transfer-encoding connection keep-alive)

  def modelos(conn, o) do
    peticion = Finch.build(:get, o.llama_swap <> "/v1/models", cabeceras(conn, o))

    case Finch.request(peticion, o.finch, receive_timeout: 30_000) do
      {:ok, r} -> conn |> copiar_cabeceras(r.headers) |> send_resp(r.status, r.body)
      {:error, _} -> error(conn, 502, "llama-swap no responde")
    end
  end

  def completar(conn, o) do
    case read_body(conn, length: @limite_cuerpo) do
      {:ok, cuerpo, conn} -> reenviar(conn, cuerpo, o)
      {:more, _, conn} -> error(conn, 413, "cuerpo demasiado grande")
      {:error, _} -> error(conn, 400, "no se pudo leer el cuerpo")
    end
  end

  def error(conn, status, mensaje) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(%{error: %{message: mensaje, type: "wicker"}}))
  end

  defp reenviar(conn, cuerpo, o) do
    cuerpo = acotar(cuerpo, o.tope)

    peticion =
      Finch.build(:post, o.llama_swap <> "/v1/chat/completions", cabeceras(conn, o), cuerpo)

    conexion = self()

    {:ok, tarea} =
      Task.Supervisor.start_child(o.tareas, fn ->
        atender(conexion, peticion, modelo(cuerpo), o)
      end)

    retransmitir(conn, tarea, Process.monitor(tarea))
  end

  # Proceso de la conexión: escribe al cliente lo que le manda la tarea.
  defp retransmitir(conn, tarea, ref) do
    receive do
      {:wicker, :inicio, status, cabeceras} ->
        conn |> copiar_cabeceras(cabeceras) |> send_chunked(status) |> retransmitir(tarea, ref)

      {:wicker, :pedazo, datos} ->
        case chunk(conn, datos) do
          {:ok, conn} ->
            retransmitir(conn, tarea, ref)

          {:error, _} ->
            send(tarea, {:wicker, :cerrado})
            drenar(conn, ref)
        end

      {:wicker, :fin} ->
        Process.demonitor(ref, [:flush])
        if conn.state == :unset, do: error(conn, 502, "llama-swap no responde"), else: conn

      {:DOWN, ^ref, :process, _, _} ->
        if conn.state == :unset, do: error(conn, 502, "falla interna de Wicker"), else: conn
    end
  end

  # El cliente ya no está: solo se espera a la tarea para no dejar mensajes sueltos
  # en el buzón de la conexión.
  defp drenar(conn, ref) do
    receive do
      {:wicker, :pedazo, _} ->
        drenar(conn, ref)

      {:wicker, :fin} ->
        Process.demonitor(ref, [:flush])
        conn

      {:DOWN, ^ref, :process, _, _} ->
        conn
    end
  end

  # Tarea: pide turno, habla con llama-swap, suelta el turno y anota.
  defp atender(conexion, peticion, modelo, o) do
    t0 = ahora()
    :ok = Turno.pedir(o.turno, o.nivel)
    t1 = ahora()

    acc = %{conexion: conexion, status: nil, sse: false, primera: nil, ultimo: nil, resto: ""}

    {resultado, acc} =
      try do
        case Finch.stream(peticion, o.finch, acc, &pedazo/2, receive_timeout: @espera_pedazo) do
          {:ok, acc} -> {:ok, acc}
          {:error, _, acc} -> {:error, acc}
        end
      after
        Turno.soltar(o.turno)
      end

    t2 = ahora()
    send(conexion, {:wicker, :fin})
    {entrada, salida} = fichas(acc)

    Registro.anotar(o.registro, %{
      nivel: o.nivel,
      modelo: modelo,
      estado: if(resultado == :ok, do: acc.status, else: "error"),
      espera_s: segundos(t1 - t0),
      primera_s: acc.primera && segundos(acc.primera - t1),
      respuesta_s: segundos(t2 - t1),
      fichas_entrada: entrada,
      fichas_salida: salida,
      cliente_cerrado: cerrado?()
    })
  end

  defp pedazo({:status, status}, acc), do: %{acc | status: status}

  defp pedazo({:headers, cabeceras}, acc) do
    send(acc.conexion, {:wicker, :inicio, acc.status, cabeceras})
    tipo = Enum.find_value(cabeceras, "", fn {k, v} -> k == "content-type" && v end)
    %{acc | sse: String.starts_with?(tipo, "text/event-stream")}
  end

  # En Bandit un pedazo vacío cierra la respuesta: no se reenvía.
  defp pedazo({:data, ""}, acc), do: acc

  defp pedazo({:data, datos}, acc) do
    send(acc.conexion, {:wicker, :pedazo, datos})
    acc = %{acc | primera: acc.primera || ahora()}
    if acc.sse, do: ultimo_evento(acc, datos), else: guardar(acc, datos)
  end

  defp pedazo(_trailers, acc), do: acc

  # En SSE, `usage` o `timings` vienen en el último evento antes de `[DONE]`:
  # solo se guarda ese, y lo que quedó a medias de una línea.
  defp ultimo_evento(acc, datos) do
    [resto | completas] = (acc.resto <> datos) |> String.split("\n") |> Enum.reverse()

    ultimo =
      Enum.find_value(completas, acc.ultimo, fn
        "data: {" <> resto -> String.trim_trailing("{" <> resto)
        _ -> nil
      end)

    %{acc | ultimo: ultimo, resto: resto}
  end

  defp guardar(acc, datos) do
    if byte_size(acc.resto) + byte_size(datos) <= @limite_respuesta,
      do: %{acc | resto: acc.resto <> datos, ultimo: :completa},
      else: %{acc | resto: "", ultimo: nil}
  end

  defp fichas(%{ultimo: :completa, resto: cuerpo}), do: fichas_de(cuerpo)
  defp fichas(%{ultimo: evento}) when is_binary(evento), do: fichas_de(evento)
  defp fichas(_), do: {nil, nil}

  defp fichas_de(json) do
    case JSON.decode(json) do
      {:ok, %{"usage" => %{"prompt_tokens" => e, "completion_tokens" => s}}} -> {e, s}
      # llama-server manda `timings` aunque el cliente no pida `include_usage`.
      {:ok, %{"timings" => %{"prompt_n" => e, "predicted_n" => s}}} -> {e, s}
      _ -> {nil, nil}
    end
  end

  defp cerrado? do
    receive do
      {:wicker, :cerrado} -> true
    after
      0 -> false
    end
  end

  # Tope de fichas de salida de la entrada (RF-03): acota cuánto puede hacer esperar un
  # turno bajo a los de arriba. Se pisan las tres claves porque llama-server lee
  # `n_predict` antes que `max_tokens`; si el cliente pidió menos, se respeta lo suyo.
  # Un cuerpo que no es un objeto JSON pasa igual: llama-swap no sabría a qué modelo mandarlo.
  defp acotar(cuerpo, nil), do: cuerpo

  defp acotar(cuerpo, tope) do
    case JSON.decode(cuerpo) do
      {:ok, %{} = p} ->
        pedido = for k <- @claves_tope, n = p[k], is_integer(n) and n > 0, do: n
        n = Enum.min([tope | pedido])
        p |> Map.merge(Map.new(@claves_tope, &{&1, n})) |> JSON.encode!()

      _ ->
        cuerpo
    end
  end

  # El modelo es una etiqueta del cliente: se recorta por si alguien mete texto ahí.
  defp modelo(cuerpo) do
    case JSON.decode(cuerpo) do
      {:ok, %{"model" => m}} when is_binary(m) -> String.slice(m, 0, 100)
      _ -> nil
    end
  end

  defp cabeceras(conn, o) do
    pasan = for {k, v} <- conn.req_headers, k in ~w(content-type accept authorization), do: {k, v}

    case o.llave do
      nil -> pasan
      llave -> [{"authorization", "Bearer " <> llave} | List.keydelete(pasan, "authorization", 0)]
    end
  end

  defp copiar_cabeceras(conn, cabeceras) do
    merge_resp_headers(conn, Enum.reject(cabeceras, fn {k, _} -> k in @no_reenviar end))
  end

  defp ahora, do: System.monotonic_time(:millisecond)
  defp segundos(ms), do: Float.round(ms / 1000, 3)
end
