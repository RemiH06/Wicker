defmodule Wicker.Proxy do
  @moduledoc """
  Reenvía peticiones a llama-swap tal cual y devuelve la respuesta tal cual (RF-02).

  Cada `chat/completions` la atiende una tarea aparte que pide el turno, habla
  con llama-swap y le pasa los pedazos al proceso de la conexión. Si el cliente
  se va, la tarea sigue drenando la respuesta y suelta el turno solo cuando
  llama-swap terminó: cancelar del lado del cliente no libera al servidor.
  La tarea no está ligada a la conexión, así que eso vale también si Bandit
  mata el proceso de la conexión.

  Entrada restringida (la que trae `modelos`, hoy la baja):
  - Solo pide modelos de su lista blanca (`principal`): 403 a lo demás.
  - RF-05: antes de formarse y otra vez con el turno en la mano (la marcha y lo
    cargado cambian mientras espera) se revisa el horno. Marcha sin modelo para lo
    pedido (`ninguna`): 503 al momento. Otro modelo cargado: 503, porque pedir el
    suyo lo sacaría. Con la GPU vacía sí entra: cargar no saca a nadie. Un modelo que
    corre solo en CPU (`embeddings`) no cuenta como cargado.
  - Relevo: si lo cargado es el `relevo` de lo pedido en esa marcha (hoy `qwen` y `vision` por
    `principal` en `alta`: lo que deja cargado un trabajo por lotes), se atiende con él en vez de
    dar 503. Tampoco saca a nadie. Queda en el registro como `relevo`.
  - RF-04: si `espera_max` ms no le alcanzan para tomar el turno, 503.

  Cliente con cuota (RF-06): 429 antes de formarse si ya no le toca.

  En cualquier entrada, si descargan el modelo mientras carga (el vigilante, porque abrió
  un juego), llama-swap contesta un 500 genérico: sale como 503, porque sí conviene reintentar.
  Los 503 y 429 llevan `Retry-After`.

  Latido: Cloudflare corta con 524 si el origen pasa 125 s sin mandar nada, y entre la fila, la
  carga del modelo y una respuesta larga sin streaming eso se rebasa. A lo que llega por Cloudflare
  (trae `cf-ray`) se le manda algo que el cliente ignora tras `latido` ms de silencio: un comentario
  con SSE, un salto de línea antes del JSON sin él. El primero fija el 200; un error posterior va en
  el cuerpo, como `{"error": {"code": ...}}`. `latido` es mayor que `espera_max` para que la fila
  llena siga dando su 503.

  Un cliente con floppy no pasa por aquí tal cual: lo atiende `Wicker.Floppy`, con la misma tarea
  aparte, el mismo turno y las mismas reglas de su nivel.
  """
  import Plug.Conn

  alias Wicker.{Cuota, Floppy, Registro, Turno}

  @limite_cuerpo 20_000_000
  # Entre pedazos: llama-swap puede tardar minutos en cargar un modelo antes del primero.
  @espera_pedazo :timer.minutes(10)
  # Solo se guarda la respuesta completa (para leer `usage`) si no es SSE y cabe aquí.
  @limite_respuesta 1_000_000
  @claves_tope ~w(max_tokens max_completion_tokens n_predict)
  @no_reenviar ~w(content-length transfer-encoding connection keep-alive)
  # Segundos de `Retry-After`. Apagado: el vigilante sube de marcha tras 60 s de caber.
  @reintento_apagado 60
  @reintento_ocupado 30
  # Lo que dice llama-swap (v264, `fifo.go`) a quien esperaba un modelo que descargaron.
  @descargado "model unloaded"
  # En el comando de llama-server: el modelo no toca la VRAM.
  @solo_cpu ~r/\s(-dev|--device)\s+none\b/

  def modelos(conn, o) do
    peticion = Finch.build(:get, o.llama_swap <> "/v1/models", cabeceras(conn, o))

    case Finch.request(peticion, o.finch, receive_timeout: 30_000) do
      {:ok, r} -> conn |> copiar_cabeceras(r.headers) |> send_resp(r.status, permitidos(r, o))
      {:error, _} -> error(conn, 502, "llama-swap no responde")
    end
  end

  # Un cliente con floppy, o en una entrada restringida, solo ve lo que puede pedir (RF-02).
  defp permitidos(r, %{cliente: %{floppy: f}} = o) when is_binary(f),
    do: permitidos(r, %{o | cliente: nil, modelos: Floppy.modelos()})

  defp permitidos(%{status: 200, body: cuerpo}, %{modelos: modelos}) when is_list(modelos) do
    case JSON.decode(cuerpo) do
      {:ok, %{"data" => lista} = l} when is_list(lista) ->
        JSON.encode!(%{l | "data" => Enum.filter(lista, &(&1["id"] in modelos))})

      _ ->
        cuerpo
    end
  end

  defp permitidos(r, _o), do: r.body

  def completar(conn, o) do
    case read_body(conn, length: @limite_cuerpo) do
      {:ok, cuerpo, conn} -> despachar(conn, cuerpo, o)
      {:more, _, conn} -> error(conn, 413, "cuerpo demasiado grande")
      {:error, _} -> error(conn, 400, "no se pudo leer el cuerpo")
    end
  end

  def error(conn, status, mensaje) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(%{error: %{message: mensaje, type: "wicker"}}))
  end

  defp despachar(conn, cuerpo, %{cliente: %{floppy: f}} = o) when is_binary(f),
    do: Floppy.completar(conn, cuerpo, o)

  defp despachar(conn, cuerpo, o) do
    cuerpo = acotar(cuerpo, o.tope)
    {modelo, sse} = modelo_y_sse(cuerpo)

    peticion =
      Finch.build(:post, o.llama_swap <> "/v1/chat/completions", cabeceras(conn, o), cuerpo)

    en_tarea(conn, o, sse, &atender(&1, peticion, modelo, o))
  end

  @doc false
  # Corre `atender` en una tarea aparte con el pid de la conexión, y escribe al cliente lo que la
  # tarea le mande: `{:wicker, :inicio | :pedazo | :fin | :rechazo, ...}`. `sse` dice si el cliente
  # pidió streaming.
  def en_tarea(conn, o, sse, atender) do
    conexion = self()
    {:ok, tarea} = Task.Supervisor.start_child(o.tareas, fn -> atender.(conexion) end)

    retransmitir(conn, %{
      tarea: tarea,
      ref: Process.monitor(tarea),
      sse: sse,
      # Un cliente directo no tiene el límite de Cloudflare: conserva los códigos de siempre.
      latido: if(get_req_header(conn, "cf-ray") == [], do: :infinity, else: o.latido),
      # Si la tarea ya contestó, y si aquí cabe un latido sin partir un evento o un JSON.
      contesto: false,
      cabe: true
    })
  end

  # Proceso de la conexión: escribe al cliente lo que le manda la tarea.
  defp retransmitir(conn, m) do
    ref = m.ref

    receive do
      # Un latido ya mandó el 200: si coincide, falta solo el cuerpo. Se late otra vez porque puede
      # tardar, y este mensaje reinició la cuenta sin mandar nada.
      {:wicker, :inicio, 200, _} when conn.state == :chunked ->
        latir(conn, %{m | contesto: true})

      {:wicker, :inicio, status, _} when conn.state == :chunked ->
        conn |> fallar(m, status, "llama-swap respondió #{status}") |> drenar(ref)

      {:wicker, :inicio, status, cabeceras} ->
        conn
        |> copiar_cabeceras(cabeceras)
        |> send_chunked(status)
        |> retransmitir(%{m | contesto: true, cabe: status == 200})

      {:wicker, :pedazo, datos} ->
        escribir(conn, %{m | cabe: m.sse and String.ends_with?(datos, "\n\n")}, datos)

      {:wicker, :fin} ->
        Process.demonitor(ref, [:flush])
        if m.contesto, do: conn, else: fallar(conn, m, 502, "llama-swap no responde")

      {:wicker, :rechazo, status, mensaje, reintento} ->
        Process.demonitor(ref, [:flush])
        fallar(conn, m, status, mensaje, reintento)

      {:DOWN, ^ref, :process, _, _} ->
        if m.contesto, do: conn, else: fallar(conn, m, 502, "falla interna de Wicker")
    after
      if(m.cabe, do: m.latido, else: :infinity) -> latir(conn, m)
    end
  end

  # Un comentario de SSE o un espacio antes del JSON: el cliente los ignora y Cloudflare ve bytes.
  defp latir(%{state: :unset} = conn, m) do
    tipo = if m.sse, do: "text/event-stream", else: "application/json"
    conn |> put_resp_content_type(tipo) |> send_chunked(200) |> latir(m)
  end

  defp latir(conn, m), do: escribir(conn, m, if(m.sse, do: ": esperando\n\n", else: "\n"))

  defp escribir(conn, m, datos) do
    case chunk(conn, datos) do
      {:ok, conn} ->
        retransmitir(conn, m)

      {:error, _} ->
        send(m.tarea, {:wicker, :cerrado})
        drenar(conn, m.ref)
    end
  end

  defp fallar(conn, m, status, mensaje, reintento \\ nil)

  defp fallar(%{state: :unset} = conn, _m, status, mensaje, reintento) do
    conn = if reintento, do: put_resp_header(conn, "retry-after", "#{reintento}"), else: conn
    error(conn, status, mensaje)
  end

  # Después de un latido el 200 ya salió: el código va en el cuerpo.
  defp fallar(conn, m, status, mensaje, _reintento) do
    json = JSON.encode!(%{error: %{message: mensaje, type: "wicker", code: status}})

    case chunk(conn, if(m.sse, do: "data: #{json}\n\n", else: json)) do
      {:ok, conn} -> conn
      {:error, _} -> conn
    end
  end

  # Ya no hay nada que mandar: solo se espera a la tarea para no dejar mensajes sueltos en el buzón
  # de la conexión.
  defp drenar(conn, ref) do
    receive do
      {:DOWN, ^ref, :process, _, _} -> conn
      mensaje when elem(mensaje, 0) == :wicker -> drenar(conn, ref)
    end
  end

  # Tarea: pide turno, habla con llama-swap, suelta el turno y anota.
  defp atender(conexion, peticion, modelo, o) do
    t0 = ahora()

    case entrar(peticion, modelo, o) do
      {:ok, peticion, relevo} ->
        responder(conexion, peticion, modelo, relevo, o, t0)

      {:rechazo, status, motivo, mensaje, reintento} ->
        send(conexion, {:wicker, :rechazo, status, mensaje, reintento})

        Registro.anotar(o.registro, %{
          nivel: o.nivel,
          cliente: nombre(o),
          modelo: modelo,
          estado: status,
          rechazo: motivo,
          espera_s: segundos(ahora() - t0)
        })
    end
  end

  defp entrar(peticion, modelo, o) do
    with :ok <- cuota(o), do: formarse(peticion, modelo, o)
  end

  @doc false
  # `{:ok, peticion, relevo}` con el turno tomado, o el rechazo sin él. `relevo` es el modelo que
  # atiende en lugar del pedido (nil si es el pedido); la petición que se devuelve ya lo lleva.
  def formarse(peticion, _modelo, %{modelos: nil} = o) do
    with :ok <- Turno.pedir(o.turno, o.nivel, :infinity, nombre(o)), do: {:ok, peticion, nil}
  end

  def formarse(peticion, modelo, o) do
    with :ok <- permitido(modelo, o),
         {:ok, _} <- horno(peticion, modelo, o),
         :ok <- turno(o) do
      # Con el turno en la mano: la marcha y lo cargado pudieron cambiar en la fila.
      case horno(peticion, modelo, o) do
        {:ok, nil} ->
          {:ok, peticion, nil}

        {:ok, relevo} ->
          {:ok, con_modelo(peticion, relevo), relevo}

        rechazo ->
          Turno.soltar(o.turno)
          rechazo
      end
    end
  end

  # `modelo` salió de este mismo cuerpo, así que es un objeto JSON.
  defp con_modelo(peticion, modelo) do
    cuerpo = peticion.body |> JSON.decode!() |> Map.put("model", modelo) |> JSON.encode!()
    %{peticion | body: cuerpo}
  end

  @doc false
  def cuota(%{cliente: nil}), do: :ok

  def cuota(o) do
    case Cuota.pasar(o.cuota, o.cliente) do
      :ok ->
        :ok

      {:error, :minuto, s} ->
        {:rechazo, 429, "cuota_minuto", "demasiadas peticiones por minuto", s}

      {:error, :dia, s} ->
        {:rechazo, 429, "cuota_dia", "se acabaron las fichas de hoy", s}
    end
  end

  defp permitido(modelo, o) do
    if modelo in o.modelos,
      do: :ok,
      else:
        {:rechazo, 403, "modelo", "esta entrada solo atiende #{Enum.join(o.modelos, ", ")}", nil}
  end

  # shortcut: un cliente que se fue mientras esperaba igual recibe el turno (Bandit en HTTP/1 no
  # avisa); `espera_max` acota cuánto puede pasar. Mejorar si se ven turnos bajos con `cliente_cerrado`.
  defp turno(o) do
    case Turno.pedir(o.turno, o.nivel, o.espera_max || :infinity, nombre(o)) do
      :ok ->
        :ok

      {:error, :espera} ->
        {:rechazo, 503, "espera", "fila llena, intenta luego", @reintento_ocupado}
    end
  end

  # RF-05: qué modelo atiende lo pedido en la marcha activa y si cargarlo sacaría a otro. `{:ok, nil}`
  # si va tal cual, `{:ok, modelo}` si lo atiende el relevo ya cargado.
  # Consulta con la misma llave que la petición (la de Wicker o, sin clientes, la del cliente):
  # sin llave, llama-swap da 401 y eso se devuelve.
  defp horno(peticion, modelo, o) do
    cabeceras = List.keydelete(peticion.headers, "content-type", 0)

    with {:ok, perfiles} <- consultar("/api/profiles", cabeceras, o),
         {:ok, corriendo} <- consultar("/running", cabeceras, o) do
      activo = perfiles["active"]
      pins = Enum.find_value(perfiles["profiles"] || [], %{}, &(&1["id"] == activo && &1["pins"]))
      quiere = Map.get(pins || %{}, modelo, modelo)
      # Sin `cmd` cuenta como cargado: mejor un 503 de más que sacar un modelo de la GPU.
      cargados =
        for m <- corriendo["running"] || [], not ((m["cmd"] || "") =~ @solo_cpu), do: m["model"]

      cond do
        # llama-swap manda el pin vacío ("") en la marcha sin modelo.
        quiere in [nil, ""] ->
          {:rechazo, 503, "apagado", "horno apagado (marcha #{activo})", @reintento_apagado}

        cargados == [] or quiere in cargados ->
          {:ok, nil}

        relevo = Enum.find(cargados, &({activo, modelo, &1} in (o.relevo || []))) ->
          {:ok, relevo}

        true ->
          {:rechazo, 503, "ocupado", "la GPU tiene otro modelo cargado", @reintento_ocupado}
      end
    end
  end

  @doc false
  # También la usa Wicker.Admin para mostrar la marcha.
  def consultar(ruta, cabeceras, o) do
    peticion = Finch.build(:get, o.llama_swap <> ruta, cabeceras)

    case Finch.request(peticion, o.finch, receive_timeout: 5_000) do
      {:ok, %{status: 200, body: cuerpo}} ->
        case JSON.decode(cuerpo) do
          {:ok, %{} = datos} -> {:ok, datos}
          _ -> {:rechazo, 502, "llama-swap", "llama-swap respondió algo que no es JSON", nil}
        end

      {:ok, r} ->
        {:rechazo, r.status, "llama-swap", "llama-swap respondió #{r.status}", nil}

      {:error, _} ->
        {:rechazo, 502, "llama-swap", "llama-swap no responde", nil}
    end
  end

  defp responder(conexion, peticion, modelo, relevo, o, t0) do
    t1 = ahora()

    acc = %{
      conexion: conexion,
      status: nil,
      sse: false,
      primera: nil,
      ultimo: nil,
      resto: "",
      # Cabeceras de un 500 que aún no se manda al cliente: falta ver qué dice.
      retenidas: nil,
      descargado: false
    }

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
    acc = soltar_retenidas(acc)

    if acc.descargado do
      {:rechazo, status, _, mensaje, reintento} = rechazo_descargado()
      send(conexion, {:wicker, :rechazo, status, mensaje, reintento})
    else
      send(conexion, {:wicker, :fin})
    end

    {entrada, salida} = fichas(acc)
    if o.cliente && salida, do: Cuota.sumar(o.cuota, o.cliente, salida)

    linea = %{
      nivel: o.nivel,
      cliente: nombre(o),
      modelo: modelo,
      estado: if(resultado == :ok, do: acc.status, else: "error"),
      espera_s: segundos(t1 - t0),
      primera_s: acc.primera && segundos(acc.primera - t1),
      respuesta_s: segundos(t2 - t1),
      fichas_entrada: entrada,
      fichas_salida: salida,
      cliente_cerrado: cerrado?()
    }

    rechazo = if acc.descargado, do: %{estado: 503, rechazo: "descargado"}, else: %{}
    linea = linea |> Map.merge(rechazo) |> Map.merge(con_relevo(relevo))
    Registro.anotar(o.registro, linea)
  end

  @doc false
  # Lo que se agrega al registro cuando atendió un relevo.
  def con_relevo(nil), do: %{}
  def con_relevo(relevo), do: %{relevo: relevo}

  @doc false
  def descargado?(cuerpo), do: String.contains?(cuerpo, @descargado)

  @doc false
  def rechazo_descargado do
    {:rechazo, 503, "descargado", "descargaron el modelo mientras cargaba", @reintento_apagado}
  end

  defp pedazo({:status, status}, acc), do: %{acc | status: status}

  # llama-swap manda sus errores de una sola escritura: con el primer pedazo basta para saber.
  # Si algún día llegara partido, el cliente recibe el 500 de siempre.
  defp pedazo({:headers, cabeceras}, %{status: 500} = acc), do: %{acc | retenidas: cabeceras}

  defp pedazo({:headers, cabeceras}, acc) do
    send(acc.conexion, {:wicker, :inicio, acc.status, cabeceras})
    tipo = Enum.find_value(cabeceras, "", fn {k, v} -> k == "content-type" && v end)
    %{acc | sse: String.starts_with?(tipo, "text/event-stream")}
  end

  # En Bandit un pedazo vacío cierra la respuesta: no se reenvía.
  defp pedazo({:data, ""}, acc), do: acc
  defp pedazo({:data, _}, %{descargado: true} = acc), do: acc

  defp pedazo({:data, datos}, %{retenidas: r} = acc) when r != nil do
    if descargado?(datos),
      do: %{acc | retenidas: nil, descargado: true},
      else: pedazo({:data, datos}, soltar_retenidas(acc))
  end

  defp pedazo({:data, datos}, acc) do
    send(acc.conexion, {:wicker, :pedazo, datos})
    acc = %{acc | primera: acc.primera || ahora()}
    if acc.sse, do: ultimo_evento(acc, datos), else: guardar(acc, datos)
  end

  defp pedazo(_trailers, acc), do: acc

  defp soltar_retenidas(%{retenidas: nil} = acc), do: acc

  defp soltar_retenidas(acc) do
    send(acc.conexion, {:wicker, :inicio, acc.status, acc.retenidas})
    %{acc | retenidas: nil}
  end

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

  @doc false
  def fichas_de(json) do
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
  @doc false
  def acotar(cuerpo, nil), do: cuerpo

  def acotar(cuerpo, tope) do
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
  defp modelo_y_sse(cuerpo) do
    p = with {:ok, %{} = p} <- JSON.decode(cuerpo), do: p, else: (_ -> %{})
    {if(is_binary(p["model"]), do: String.slice(p["model"], 0, 100)), p["stream"] == true}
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

  defp nombre(%{cliente: %{nombre: n}}), do: n
  defp nombre(_), do: nil

  defp ahora, do: System.monotonic_time(:millisecond)

  @doc false
  def segundos(ms), do: Float.round(ms / 1000, 3)
end
