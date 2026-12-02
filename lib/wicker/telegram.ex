defmodule Wicker.Telegram do
  @moduledoc """
  Adaptador de Telegram (RF-09): un cliente bajo más de Wicker.

  Le pregunta a Telegram por mensajes nuevos (long polling con `getUpdates`): nadie se conecta a
  Wicker desde fuera, así que no hay nada que publicar. Solo atiende chats privados de los IDs
  permitidos; lo demás se ignora sin responder ni registrar. Las respuestas salen de la API de
  Wicker con la llave propia del adaptador, así que llevan nivel, cuota y registro como cualquier
  cliente.

  El historial vive solo en la memoria de este proceso, con tope de mensajes y de caracteres. Se
  borra con /nuevo, tras `@inactivo_ms` sin mensajes o al reiniciar. Nunca va a disco ni al log:
  `format_status/1` lo oculta de los reportes de caída.

  Un mensaje a la vez por chat: mientras se contesta uno, los siguientes reciben un aviso.
  """
  use GenServer
  require Logger

  @sondeo_s 50
  @reintento_ms 5_000
  # Por debajo del contexto de 32k de `principal` y `polymath`, con lugar para la respuesta.
  @max_mensajes 20
  @max_caracteres 16_000
  @inactivo_ms 6 * 60 * 60 * 1000
  @barrido_ms 10 * 60 * 1000
  # Fila de la entrada baja (80 a 120 s) más el tope de fichas (~30 s), con margen.
  @respuesta_ms 240_000
  # "Escribiendo..." dura 5 s en Telegram.
  @escribiendo_ms 4_000

  @ayuda """
  Hola. Escríbeme y te contesto con un modelo local.
  /nuevo empieza una conversación desde cero.
  No guardo lo que escribes: la conversación vive en memoria y se borra tras 6 horas sin mensajes.
  """

  @doc """
  Opciones: `:token` del bot, `:llave` de Wicker del adaptador, `:permitidos` (IDs de usuario),
  `:modelo`, `:api` (base de la API de Wicker, con `/v1`), y para pruebas `:telegram` (base de la
  Bot API) y `:name`.
  """
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @impl true
  def init(opts) do
    conf = %{
      token: Keyword.fetch!(opts, :token),
      telegram: Keyword.get(opts, :telegram, "https://api.telegram.org"),
      api: Keyword.fetch!(opts, :api),
      llave: Keyword.fetch!(opts, :llave),
      modelo: Keyword.fetch!(opts, :modelo)
    }

    Process.send_after(self(), :barrer, @barrido_ms)

    {:ok,
     %{
       conf: conf,
       permitidos: MapSet.new(Keyword.fetch!(opts, :permitidos)),
       offset: nil,
       sondeo: nil,
       chats: %{},
       tareas: %{}
     }, {:continue, :sondear}}
  end

  @impl true
  def handle_continue(:sondear, e), do: {:noreply, sondear(e)}

  @impl true
  def handle_info({ref, resultado}, %{sondeo: ref} = e) do
    Process.demonitor(ref, [:flush])

    case resultado do
      {:ok, updates} ->
        e = Enum.reduce(updates, e, &atender/2)
        ids = Enum.map(updates, & &1["update_id"])
        offset = if ids == [], do: e.offset, else: Enum.max(ids) + 1
        {:noreply, sondear(%{e | offset: offset})}

      {:error, motivo} ->
        # 409: otro proceso sondea con el mismo token (por ejemplo, uno de desarrollo).
        Logger.warning("telegram: getUpdates falló (#{inspect(motivo)})")
        Process.send_after(self(), :sondear, @reintento_ms)
        {:noreply, %{e | sondeo: nil}}
    end
  end

  def handle_info({:DOWN, ref, _, _, _}, %{sondeo: ref} = e) do
    Process.send_after(self(), :sondear, @reintento_ms)
    {:noreply, %{e | sondeo: nil}}
  end

  def handle_info({ref, resultado}, e) when is_map_key(e.tareas, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, terminar(e, ref, resultado)}
  end

  def handle_info({:DOWN, ref, _, _, _}, e) when is_map_key(e.tareas, ref),
    do: {:noreply, terminar(e, ref, :error)}

  def handle_info(:sondear, e), do: {:noreply, sondear(e)}

  def handle_info(:barrer, e) do
    Process.send_after(self(), :barrer, @barrido_ms)
    ahora = System.monotonic_time(:millisecond)
    viejo? = fn {_, c} -> not c.ocupado and ahora - c.visto > @inactivo_ms end
    {:noreply, %{e | chats: Map.reject(e.chats, viejo?)}}
  end

  def handle_info(_, e), do: {:noreply, e}

  # El estado (historial y token) y el último mensaje (puede ser una respuesta) quedan fuera de
  # los reportes de caída: ahí irían al log.
  @impl true
  def format_status(status) do
    status
    |> Map.update(:state, nil, fn e -> %{chats: map_size(e.chats), offset: e.offset} end)
    |> Map.replace(:message, :oculto)
    |> Map.replace(:log, [])
  end

  # ── Telegram ──────────────────────────────────────────────────────────────────────────────

  defp sondear(e) do
    %{conf: conf, offset: offset} = e
    tarea = Task.Supervisor.async_nolink(Wicker.Tareas, fn -> actualizaciones(conf, offset) end)
    %{e | sondeo: tarea.ref}
  end

  defp actualizaciones(conf, offset) do
    params = %{timeout: @sondeo_s, allowed_updates: ["message"]}
    params = if offset, do: Map.put(params, :offset, offset), else: params
    telegram(conf, "getUpdates", params, (@sondeo_s + 10) * 1000)
  end

  # El token va en la ruta: nunca se imprime la URL ni el error de Finch completo.
  defp telegram(conf, metodo, params, espera \\ 30_000) do
    url = "#{conf.telegram}/bot#{conf.token}/#{metodo}"

    peticion =
      Finch.build(:post, url, [{"content-type", "application/json"}], JSON.encode!(params))

    case Finch.request(peticion, Wicker.Finch, receive_timeout: espera) do
      {:ok, %{status: 200, body: cuerpo}} ->
        case JSON.decode(cuerpo) do
          {:ok, %{"ok" => true, "result" => r}} -> {:ok, r}
          _ -> {:error, :respuesta}
        end

      {:ok, %{status: s}} ->
        {:error, s}

      {:error, _} ->
        {:error, :red}
    end
  end

  defp decir(conf, chat, texto) do
    Task.Supervisor.start_child(Wicker.Tareas, fn ->
      telegram(conf, "sendMessage", %{chat_id: chat, text: texto})
    end)
  end

  # ── Conversaciones ────────────────────────────────────────────────────────────────────────

  defp atender(
         %{
           "message" =>
             %{"chat" => %{"id" => chat, "type" => "private"}, "from" => %{"id" => quien}} = m
         },
         e
       ) do
    cond do
      not MapSet.member?(e.permitidos, quien) -> e
      is_binary(m["text"]) -> mensaje(e, chat, String.trim(m["text"]))
      true -> tap(e, fn _ -> decir(e.conf, chat, "Por ahora solo leo texto.") end)
    end
  end

  defp atender(_, e), do: e

  defp mensaje(e, chat, texto) do
    c = Map.get(e.chats, chat, %{historial: [], ocupado: false, visto: 0})

    cond do
      c.ocupado ->
        decir(e.conf, chat, "Todavía estoy contestando tu mensaje anterior.")
        e

      texto in ["/start", "/help", "/ayuda"] ->
        decir(e.conf, chat, @ayuda)
        e

      texto == "/nuevo" ->
        decir(e.conf, chat, "Listo, empezamos de cero.")
        %{e | chats: Map.delete(e.chats, chat)}

      texto == "" ->
        e

      true ->
        pregunta = %{role: "user", content: texto}
        conf = e.conf
        mensajes = c.historial ++ [pregunta]

        tarea =
          Task.Supervisor.async_nolink(Wicker.Tareas, fn -> responder(conf, chat, mensajes) end)

        c = %{c | ocupado: true, visto: System.monotonic_time(:millisecond)}

        %{
          e
          | chats: Map.put(e.chats, chat, c),
            tareas: Map.put(e.tareas, tarea.ref, {chat, pregunta})
        }
    end
  end

  defp terminar(e, ref, resultado) do
    {{chat, pregunta}, tareas} = Map.pop(e.tareas, ref)

    chats =
      Map.update!(e.chats, chat, fn c ->
        case resultado do
          {:ok, texto} ->
            historial = recortar(c.historial ++ [pregunta, %{role: "assistant", content: texto}])
            %{c | historial: historial, ocupado: false}

          _ ->
            %{c | ocupado: false}
        end
      end)

    %{e | chats: chats, tareas: tareas}
  end

  # El historial va en pares pregunta y respuesta: se tira de dos en dos para que siga empezando
  # por el usuario (algunas plantillas de chat lo exigen).
  defp recortar([_, _ | resto] = h) do
    caracteres = h |> Enum.map(&String.length(&1.content)) |> Enum.sum()
    if length(h) > @max_mensajes or caracteres > @max_caracteres, do: recortar(resto), else: h
  end

  defp recortar(h), do: h

  # Corre en una tarea. Devuelve `{:ok, texto}` solo si la respuesta llegó al chat completa.
  defp responder(conf, chat, mensajes) do
    escribiendo = spawn_link(fn -> escribiendo(conf, chat) end)

    resultado =
      try do
        preguntar(conf, mensajes)
      after
        # Ligado no basta: la tarea termina con :normal y eso no lo detiene.
        Process.unlink(escribiendo)
        Process.exit(escribiendo, :kill)
      end

    case resultado do
      {:ok, texto} ->
        enviado =
          Enum.all?(partes(texto), fn parte ->
            match?({:ok, _}, telegram(conf, "sendMessage", %{chat_id: chat, text: parte}))
          end)

        if enviado, do: {:ok, texto}, else: :error

      {:error, aviso} ->
        telegram(conf, "sendMessage", %{chat_id: chat, text: aviso})
        :error
    end
  rescue
    # Una caída imprimiría la pila con sus argumentos, y ahí va la conversación.
    ex ->
      Logger.error("telegram: la respuesta falló (#{inspect(ex.__struct__)})")
      :error
  end

  defp escribiendo(conf, chat) do
    telegram(conf, "sendChatAction", %{chat_id: chat, action: "typing"})
    Process.sleep(@escribiendo_ms)
    escribiendo(conf, chat)
  end

  defp preguntar(conf, mensajes) do
    cabeceras = [{"authorization", "Bearer " <> conf.llave}, {"content-type", "application/json"}]
    cuerpo = JSON.encode!(%{model: conf.modelo, messages: mensajes})
    peticion = Finch.build(:post, conf.api <> "/chat/completions", cabeceras, cuerpo)

    case Finch.request(peticion, Wicker.Finch, receive_timeout: @respuesta_ms) do
      {:ok, %{status: 200, body: b}} ->
        case JSON.decode(b) do
          {:ok, %{"choices" => [%{"message" => %{"content" => t}} | _]}}
          when is_binary(t) and t != "" ->
            {:ok, t}

          _ ->
            {:error, "No me llegó una respuesta que entienda. Intenta de nuevo."}
        end

      {:ok, %{status: 429} = r} ->
        {:error, "Llegaste al límite de mensajes. Intenta #{cuando(r)}."}

      {:ok, %{status: 503} = r} ->
        {:error, "El modelo no está disponible ahorita. Intenta #{cuando(r)}."}

      {:ok, %{status: s}} ->
        Logger.warning("telegram: Wicker respondió #{s}")
        {:error, "Algo falló de mi lado (#{s})."}

      {:error, _} ->
        {:error, "No pude hablar con el modelo. Intenta en un rato."}
    end
  end

  defp cuando(r) do
    with [s] <- for({"retry-after", v} <- r.headers, do: v),
         {n, ""} <- Integer.parse(s) do
      if n < 120, do: "en #{n} segundos", else: "en #{div(n, 60)} minutos"
    else
      _ -> "en un rato"
    end
  end

  # Telegram admite 4096 unidades UTF-16 por mensaje; 2048 puntos de código caben siempre.
  defp partes(texto),
    do: texto |> String.codepoints() |> Enum.chunk_every(2048) |> Enum.map(&Enum.join/1)
end
