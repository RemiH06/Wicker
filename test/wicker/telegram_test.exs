defmodule Wicker.TelegramTest do
  use ExUnit.Case, async: true

  alias Wicker.{Telegram, TelegramFalso}

  @token "123:abc"
  @remi 111
  @ajeno 999

  # API de Wicker de mentiras: avisa cada petición y contesta lo que diga `responder`.
  defmodule Api do
    use Plug.Router, copy_opts_to_assign: :api

    plug :match
    plug :dispatch

    @impl true
    def init(opts), do: Map.new(opts)

    post "/v1/chat/completions" do
      {:ok, cuerpo, conn} = read_body(conn)
      peticion = JSON.decode!(cuerpo)
      send(conn.assigns.api.avisar, {:api, get_req_header(conn, "authorization"), peticion})
      {status, cabeceras, texto} = conn.assigns.api.responder.(peticion)
      respuesta = %{choices: [%{message: %{role: "assistant", content: texto}}]}

      conn
      |> merge_resp_headers(cabeceras)
      |> put_resp_content_type("application/json")
      |> send_resp(status, JSON.encode!(respuesta))
    end
  end

  defp escuchar(plug) do
    spec = {Bandit, plug: plug, port: 0, ip: :loopback, startup_log: false}
    pid = start_supervised!(Supervisor.child_spec(spec, id: make_ref()))
    {:ok, {_, puerto}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{puerto}"
  end

  defp eco(p), do: {200, [], "eco #{length(p["messages"])}"}

  defp responder(:eco, _), do: &eco/1
  defp responder(:cuota, _), do: fn _ -> {429, [{"retry-after", "42"}], ""} end
  defp responder(:larga, _), do: fn _ -> {200, [], String.duplicate("ñ", 5000)} end

  defp responder(:lenta, yo) do
    fn p ->
      send(yo, {:lenta, self()})
      receive do: (:sigue -> eco(p))
    end
  end

  setup ctx do
    yo = self()
    updates = start_supervised!({Agent, fn -> [] end})
    telegram = escuchar({TelegramFalso, token: @token, updates: updates, avisar: yo})
    api = escuchar({Api, avisar: yo, responder: responder(ctx[:api] || :eco, yo)})

    bot =
      start_supervised!(
        {Telegram,
         token: @token,
         telegram: telegram,
         api: api <> "/v1",
         llave: "llave-del-bot",
         modelo: "principal",
         permitidos: [@remi],
         name: ctx.test}
      )

    {:ok, updates: updates, bot: bot}
  end

  defp respuesta(chat) do
    assert_receive {:telegram, "sendMessage", %{"chat_id" => ^chat, "text" => texto}}, 2_000
    texto
  end

  # La respuesta llega al chat un instante antes de que el adaptador marque el chat libre.
  defp libre(bot, intentos \\ 100) do
    cond do
      :sys.get_state(bot).tareas == %{} -> :ok
      intentos == 0 -> flunk("el chat sigue ocupado")
      true -> Process.sleep(5) && libre(bot, intentos - 1)
    end
  end

  defp platicar(ctx, texto) do
    TelegramFalso.mandar(ctx.updates, @remi, texto)
    r = respuesta(@remi)
    libre(ctx.bot)
    r
  end

  test "contesta a un permitido con su llave y su modelo, y recuerda la conversación", ctx do
    assert platicar(ctx, "hola") == "eco 1"

    assert_received {:api, ["Bearer llave-del-bot"],
                     %{
                       "model" => "principal",
                       "messages" => [%{"role" => "user", "content" => "hola"}]
                     }}

    assert platicar(ctx, "¿y luego?") == "eco 3"

    assert_received {:api, _,
                     %{"messages" => [_, %{"role" => "assistant", "content" => "eco 1"}, _]}}
  end

  test "ignora a quien no está en la lista y los grupos, sin contestar", ctx do
    TelegramFalso.mandar(ctx.updates, @ajeno, "hola")
    TelegramFalso.mandar(ctx.updates, @remi, "hola", chat: -5, tipo: "group")
    assert platicar(ctx, "ya") == "eco 1"
    assert_received {:api, _, %{"messages" => [%{"content" => "ya"}]}}
    refute_received {:api, _, _}
    refute_received {:telegram, "sendMessage", _}
  end

  test "/nuevo borra el historial", ctx do
    platicar(ctx, "hola")
    assert platicar(ctx, "/nuevo") =~ "de cero"
    assert platicar(ctx, "otra vez") == "eco 1"
  end

  test "sin texto pide texto", ctx do
    assert platicar(ctx, nil) =~ "solo leo texto"
    refute_received {:api, _, _}
  end

  @tag api: :cuota
  test "un 429 dice cuándo volver y no entra al historial", ctx do
    assert platicar(ctx, "hola") =~ "42 segundos"
    assert :sys.get_state(ctx.bot).chats[@remi].historial == []
  end

  @tag api: :lenta
  test "un mensaje mientras contesta otro recibe aviso y no va al modelo", ctx do
    TelegramFalso.mandar(ctx.updates, @remi, "hola")
    assert_receive {:lenta, api}, 2_000
    TelegramFalso.mandar(ctx.updates, @remi, "otra")
    assert respuesta(@remi) =~ "Todavía"
    send(api, :sigue)
    assert respuesta(@remi) == "eco 1"
    assert_received {:api, _, %{"messages" => [%{"content" => "hola"}]}}
    refute_received {:api, _, _}
  end

  @tag api: :larga
  test "parte una respuesta larga en mensajes que caben en Telegram", ctx do
    TelegramFalso.mandar(ctx.updates, @remi, "hola")
    partes = for _ <- 1..3, do: respuesta(@remi)
    assert Enum.map(partes, &String.length/1) == [2048, 2048, 904]
    assert Enum.join(partes) == String.duplicate("ñ", 5000)
  end

  test "recorta el historial de dos en dos y sigue empezando por el usuario", ctx do
    for i <- 1..12, do: platicar(ctx, "mensaje #{i}")
    mensajes = for {:api, _, %{"messages" => m}} <- recibidos(), do: m
    ultimo = List.last(mensajes)
    assert length(ultimo) == 21
    assert hd(ultimo)["role"] == "user"
  end

  test "si muere, el supervisor lo levanta y sigue contestando (RF-09)", ctx do
    Process.exit(ctx.bot, :kill)
    nuevo = esperar_otro(ctx.test, ctx.bot)
    assert platicar(%{ctx | bot: nuevo}, "¿sigues?") == "eco 1"
  end

  test "el historial y el token no salen en el estado que se imprime al caer", ctx do
    platicar(ctx, "hola secreta")
    impreso = inspect(:sys.get_status(ctx.bot))
    refute impreso =~ "secreta"
    refute impreso =~ @token
  end

  defp recibidos(acc \\ []) do
    receive do
      m -> recibidos([m | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp esperar_otro(nombre, viejo, intentos \\ 100) do
    case Process.whereis(nombre) do
      pid when is_pid(pid) and pid != viejo -> pid
      _ when intentos == 0 -> flunk("no se levantó")
      _ -> Process.sleep(5) && esperar_otro(nombre, viejo, intentos - 1)
    end
  end
end
