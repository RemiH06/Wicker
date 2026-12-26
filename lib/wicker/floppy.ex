defmodule Wicker.Floppy do
  @moduledoc """
  Clientes con floppy (RF-10 a RF-12): una llave atada a una colección de Doll. La respuesta son
  solo citas textuales de esa colección, comprobadas, o «No encontrado».

  Lo que redacta el modelo no sale: una cita real no prueba el resto del texto, y una pregunta que
  mezcla algo de la colección con algo ajeno sacaba las dos respuestas. De eso se encarga Doll, que
  arma el `final`.

  Doll (`doll servir`) busca, arma el cuerpo del chat y verifica las citas, sin llamar al modelo.
  Wicker pone la llave, el turno, el nivel y las cuotas, y es el único que habla con llama-swap:

  1. Del chat solo se toma el último mensaje del usuario. Modelo, `system`, herramientas y formato
     del cliente se ignoran; el floppy sale de su registro, nunca de la petición.
  2. Doll recibe la pregunta y devuelve el cuerpo para el modelo o «No encontrado», que sale sin
     tomar turno.
  3. Con el turno en la mano, el modelo contesta. El turno se suelta antes de volver con Doll.
  4. Doll verifica y da el texto final, o un segundo y último cuerpo (otra vez al paso 3).

  Al cliente solo le llega el `final` de Doll. Si Doll no contesta, no conoce el floppy o responde
  algo fuera del contrato, 503: nunca cae a chat libre. Con `stream: true` el texto va en un solo
  evento al final, porque no se puede verificar a medias.

  Una pregunta es una petición para la cuota por minuto aunque gaste dos turnos; las fichas de los
  dos sí se suman. El registro lleva una línea por pregunta con el floppy, tiempos y conteos.
  """
  alias Wicker.{Cuota, Proxy, Registro, Turno}

  # Lo único que ve el cliente, pida lo que pida.
  @modelo "principal"
  @intentos 2
  # Bytes. Doll acepta 4000 caracteres y él los cuenta; esto evita mandarle algo que seguro no cabe.
  @limite_consulta 16_000
  # Buscar y verificar toman milisegundos; rehacer el índice la primera vez, más.
  @espera_doll :timer.seconds(30)
  @espera_modelo :timer.minutes(10)
  @reintento_doll 30

  @doc "Los modelos que ve un cliente con floppy en `/v1/models`."
  def modelos, do: [@modelo]

  def completar(conn, cuerpo, o) do
    peticion = with {:ok, %{} = p} <- JSON.decode(cuerpo), do: p, else: (_ -> %{})
    consulta = consulta(peticion["messages"])

    cond do
      consulta == "" ->
        Proxy.error(conn, 400, "falta el texto del mensaje del usuario")

      byte_size(consulta) > @limite_consulta ->
        Proxy.error(conn, 400, "la pregunta es demasiado larga")

      true ->
        sse = peticion["stream"] == true
        Proxy.en_tarea(conn, o, sse, &atender(&1, consulta, sse, o))
    end
  end

  # El último mensaje del usuario; "" si no hay o no trae texto.
  defp consulta(mensajes) when is_list(mensajes) do
    case mensajes |> Enum.reverse() |> Enum.find(&match?(%{"role" => "user"}, &1)) do
      %{"content" => texto} when is_binary(texto) ->
        String.trim(texto)

      %{"content" => partes} when is_list(partes) ->
        textos = for %{"type" => "text", "text" => t} when is_binary(t) <- partes, do: t
        textos |> Enum.join("\n") |> String.trim()

      _ ->
        ""
    end
  end

  defp consulta(_), do: ""

  # `m` junta lo que va al registro y al `usage`: milisegundos, fichas e intentos.
  defp atender(conexion, consulta, sse, o) do
    m = %{
      modelo: nil,
      relevo: nil,
      intentos: 0,
      doll: 0,
      espera: 0,
      respuesta: 0,
      entrada: 0,
      salida: 0
    }

    {resultado, m} =
      case Proxy.cuota(o) do
        :ok -> paso(%{floppy: o.cliente.floppy, consulta: consulta}, m, o)
        rechazo -> {rechazo, m}
      end

    case resultado do
      {:final, texto, _} ->
        {tipo, datos} = respuesta(texto, sse, m)
        send(conexion, {:wicker, :inicio, 200, [{"content-type", tipo}]})
        send(conexion, {:wicker, :pedazo, datos})
        send(conexion, {:wicker, :fin})

      {:rechazo, status, _, mensaje, reintento} ->
        send(conexion, {:wicker, :rechazo, status, mensaje, reintento})
    end

    anotar(resultado, m, o)
  end

  # Un viaje a Doll. Si pide el modelo, se corre y se regresa con la salida.
  defp paso(datos, m, o) do
    {respuesta, ms} = medir(fn -> doll(datos, o) end)
    m = sumar(m, %{doll: ms})

    case respuesta do
      {:pedir, pedido} when m.intentos < @intentos ->
        case modelo(pedido, m, o) do
          {{:ok, salida}, m} ->
            datos |> Map.merge(%{salida: salida, intento: m.intentos}) |> paso(m, o)

          {rechazo, m} ->
            {rechazo, m}
        end

      {:pedir, _} ->
        {falla("pidió un turno de más"), m}

      final_o_rechazo ->
        {final_o_rechazo, m}
    end
  end

  defp doll(_datos, %{doll: nil}), do: falla("no está configurado")

  defp doll(datos, o) do
    cabeceras = [{"content-type", "application/json"}]
    peticion = Finch.build(:post, o.doll, cabeceras, JSON.encode!(datos))

    case Finch.request(peticion, o.finch, receive_timeout: @espera_doll) do
      {:ok, %{status: 200, body: cuerpo}} ->
        contrato(JSON.decode(cuerpo))

      # Lo único que puso el cliente es la consulta; ya con `salida`, la culpa no es suya.
      {:ok, %{status: 400}} when not is_map_key(datos, :salida) ->
        {:rechazo, 400, "consulta", "la pregunta es demasiado larga", nil}

      {:ok, r} ->
        falla("respondió #{r.status}")

      {:error, _} ->
        falla("no responde")
    end
  end

  defp contrato({:ok, %{"pedir" => %{"model" => m} = pedido}}) when is_binary(m),
    do: {:pedir, pedido}

  defp contrato({:ok, %{"final" => texto, "no_encontrado" => true}}) when is_binary(texto),
    do: {:final, texto, true}

  # Sin citas y sin decir que no encontró sería texto del modelo sin comprobar: no pasa.
  defp contrato({:ok, %{"final" => texto, "citas" => [_ | _]}}) when is_binary(texto),
    do: {:final, texto, false}

  defp contrato(_), do: falla("respondió algo fuera del contrato")

  defp falla(que),
    do: {:rechazo, 503, "doll", "el servicio de floppies #{que}", @reintento_doll}

  # Un turno del modelo con el cuerpo de Doll y las reglas del nivel. Devuelve `{:ok, texto}` o el
  # rechazo, siempre con el turno suelto.
  # shortcut: pasar por un mapa ordena las claves por nombre, y llama-server arma la gramática en el
  # orden del esquema. Hoy coinciden (`citas`, `no_encontrado`, `respuesta`); si el esquema de Doll
  # deja de ser alfabético, decodificar conservando el orden (también en `Proxy.acotar/2`).
  defp modelo(%{"model" => modelo} = pedido, m, o) do
    cabeceras = [{"content-type", "application/json"}, {"authorization", "Bearer " <> o.llave}]
    cuerpo = pedido |> JSON.encode!() |> Proxy.acotar(o.tope)
    peticion = Finch.build(:post, o.llama_swap <> "/v1/chat/completions", cabeceras, cuerpo)

    {entrada, ms} = medir(fn -> Proxy.formarse(peticion, modelo, o) end)
    m = sumar(%{m | modelo: modelo}, %{espera: ms})

    case entrada do
      {:ok, peticion, relevo} ->
        {r, ms} = medir(fn -> pedir_y_soltar(peticion, o) end)
        {salida, {e, s}} = leer(r)
        Cuota.sumar(o.cuota, o.cliente, s || 0)
        m = %{m | relevo: relevo || m.relevo}
        {salida, sumar(m, %{intentos: 1, respuesta: ms, entrada: e || 0, salida: s || 0})}

      rechazo ->
        {rechazo, m}
    end
  end

  defp pedir_y_soltar(peticion, o) do
    Finch.request(peticion, o.finch, receive_timeout: @espera_modelo)
  after
    Turno.soltar(o.turno)
  end

  # El texto del modelo y sus fichas. Un contenido que no es texto va vacío: Doll lo trata como
  # cualquier salida fuera de esquema.
  defp leer({:ok, %{status: 200, body: cuerpo}}) do
    texto =
      case JSON.decode(cuerpo) do
        {:ok, %{"choices" => [%{"message" => %{"content" => t}} | _]}} when is_binary(t) -> t
        _ -> ""
      end

    {{:ok, texto}, Proxy.fichas_de(cuerpo)}
  end

  defp leer({:ok, r}) do
    rechazo =
      if r.status == 500 and Proxy.descargado?(r.body),
        do: Proxy.rechazo_descargado(),
        else: {:rechazo, 502, "llama-swap", "llama-swap respondió #{r.status}", nil}

    {rechazo, {nil, nil}}
  end

  defp leer({:error, _}),
    do: {{:rechazo, 502, "llama-swap", "llama-swap no responde", nil}, {nil, nil}}

  # Con forma de chat de OpenAI.
  defp respuesta(texto, sse, m) do
    comun = %{
      id: "chatcmpl-" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower),
      created: System.os_time(:second),
      model: @modelo
    }

    uso = %{
      prompt_tokens: m.entrada,
      completion_tokens: m.salida,
      total_tokens: m.entrada + m.salida
    }

    mensaje = %{role: "assistant", content: texto}

    if sse do
      comun = Map.put(comun, :object, "chat.completion.chunk")
      uno = %{choices: [%{index: 0, delta: mensaje, finish_reason: nil}]}
      fin = %{choices: [%{index: 0, delta: %{}, finish_reason: "stop"}], usage: uso}
      eventos = for e <- [uno, fin], do: "data: #{JSON.encode!(Map.merge(comun, e))}\n\n"
      {"text/event-stream", Enum.join(eventos) <> "data: [DONE]\n\n"}
    else
      opcion = %{index: 0, message: mensaje, finish_reason: "stop"}
      cuerpo = Map.merge(comun, %{object: "chat.completion", choices: [opcion], usage: uso})
      {"application/json", JSON.encode!(cuerpo)}
    end
  end

  defp anotar(resultado, m, o) do
    final =
      case resultado do
        {:final, _, no_encontrado} -> %{estado: 200, no_encontrado: no_encontrado}
        {:rechazo, status, motivo, _, _} -> %{estado: status, rechazo: motivo}
      end

    linea = %{
      nivel: o.nivel,
      cliente: o.cliente.nombre,
      floppy: o.cliente.floppy,
      modelo: m.modelo,
      intentos: m.intentos,
      doll_s: Proxy.segundos(m.doll),
      espera_s: Proxy.segundos(m.espera),
      respuesta_s: Proxy.segundos(m.respuesta),
      fichas_entrada: m.entrada,
      fichas_salida: m.salida
    }

    linea = linea |> Map.merge(final) |> Map.merge(Proxy.con_relevo(m.relevo))
    Registro.anotar(o.registro, linea)
  end

  defp sumar(m, nuevos), do: Map.merge(m, nuevos, fn _, a, b -> a + b end)

  defp medir(fun) do
    t0 = System.monotonic_time(:millisecond)
    r = fun.()
    {r, System.monotonic_time(:millisecond) - t0}
  end
end
