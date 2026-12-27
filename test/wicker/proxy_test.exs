defmodule Wicker.ProxyTest do
  use ExUnit.Case, async: true

  import Wicker.Prueba
  alias Wicker.Turno

  setup context do
    # Nombre aleatorio y no `unique_integer`: ese se repite entre corridas, y una tarea
    # que anota después del `on_exit` deja el archivo para la siguiente.
    nombre = Base.url_encode64(:crypto.strong_rand_bytes(9))
    registro = Path.join(System.tmp_dir!(), "wicker-#{nombre}.jsonl")
    on_exit(fn -> File.rm(registro) end)

    {:ok,
     turno:
       start_supervised!({Turno, name: context.test, paciencia: context[:paciencia] || 60_000}),
     cuota: start_supervised!({Wicker.Cuota, name: :"#{context.test} cuota"}),
     registro: registro}
  end

  defp escuchar(plug) do
    spec = {Bandit, plug: plug, port: 0, ip: :loopback, startup_log: false}
    pid = start_supervised!(Supervisor.child_spec(spec, id: make_ref()))
    {:ok, {_, puerto}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{puerto}"
  end

  defp falso(opts \\ []),
    do: escuchar({Wicker.LlamaFalso, Keyword.put_new(opts, :avisar, self())})

  # `tope`, `modelos`, `espera_max` y `relevo` en `extra` van a las restricciones del nivel de la entrada.
  defp wicker(ctx, llama, nivel, extra \\ []) do
    {restricciones, extra} = Keyword.split(extra, [:tope, :modelos, :espera_max, :relevo])

    escuchar(
      {Wicker.Router,
       [
         nivel: nivel,
         llama_swap: llama,
         turno: ctx.turno,
         cuota: ctx.cuota,
         registro: ctx.registro,
         niveles: %{nivel => Map.new(restricciones)}
       ] ++ extra}
    )
  end

  defp cuerpo(etiqueta, stream, extra \\ %{}) do
    %{model: "principal", stream: stream, messages: [%{role: "user", content: etiqueta}]}
    |> Map.merge(extra)
    |> JSON.encode!()
  end

  # Status y pedazos, cada uno con los ms que tardó en llegar desde que se mandó la petición.
  defp pedir(url, etiqueta, opts \\ []) do
    cabeceras = [{"content-type", "application/json"} | Keyword.get(opts, :cabeceras, [])]

    peticion =
      Finch.build(
        :post,
        url <> "/v1/chat/completions",
        cabeceras,
        cuerpo(etiqueta, Keyword.get(opts, :stream, true), Keyword.get(opts, :extra, %{}))
      )

    t0 = System.monotonic_time(:millisecond)

    {:ok, r} =
      Finch.stream(peticion, Wicker.Finch, %{status: nil, cabeceras: [], pedazos: []}, fn
        {:status, s}, acc ->
          %{acc | status: s}

        {:headers, h}, acc ->
          %{acc | cabeceras: h}

        {:data, d}, acc ->
          %{acc | pedazos: [{System.monotonic_time(:millisecond) - t0, d} | acc.pedazos]}

        _, acc ->
          acc
      end)

    %{r | pedazos: Enum.reverse(r.pedazos)}
  end

  defp texto(r), do: r.pedazos |> Enum.map(&elem(&1, 1)) |> IO.iodata_to_binary()

  # La tarea anota después de cerrar la respuesta: se espera a que aparezcan las líneas.
  defp lineas(ruta, n, intentos \\ 100) do
    ls = with {:ok, t} <- File.read(ruta), do: String.split(t, "\n", trim: true), else: (_ -> [])

    cond do
      length(ls) >= n -> Enum.map(ls, &JSON.decode!/1)
      intentos == 0 -> flunk("esperaba #{n} líneas en el registro, hay #{length(ls)}")
      true -> Process.sleep(10) && lineas(ruta, n, intentos - 1)
    end
  end

  test "RF-02: sin streaming, la respuesta llega idéntica a la de llama-swap", ctx do
    llama = falso()
    via = pedir(wicker(ctx, llama, :alto), "hola", stream: false)

    assert via.status == 200
    assert texto(via) == texto(pedir(llama, "hola", stream: false))
  end

  test "RF-02: con streaming, cada evento sale en cuanto llega y el texto es idéntico", ctx do
    llama = falso(fichas: 3, retardo: 100)
    via = pedir(wicker(ctx, llama, :alto), "hola")

    assert via.status == 200
    assert texto(via) == texto(pedir(llama, "hola"))
    {primero, _} = hd(via.pedazos)
    {ultimo, _} = List.last(via.pedazos)

    assert ultimo - primero >= 150,
           "los pedazos llegaron juntos: #{inspect(Enum.map(via.pedazos, &elem(&1, 0)))}"
  end

  test "RF-00: un bajo que llegó antes espera a un alto que entra por otro puerto", ctx do
    llama = falso(fichas: 2, retardo: 100)
    alto = wicker(ctx, llama, :alto)
    bajo = wicker(ctx, llama, :bajo)

    ocupa = Task.async(fn -> pedir(bajo, "ocupa") end)
    assert_receive {:llama, :inicio, "ocupa", _}, 1000
    b = Task.async(fn -> pedir(bajo, "bajo") end)
    espera_fila(ctx.turno, 1)
    a = Task.async(fn -> pedir(alto, "alto") end)
    espera_fila(ctx.turno, 2)

    assert_receive {:llama, :inicio, "alto", _}, 1000
    refute_received {:llama, :inicio, "bajo", _}
    assert_receive {:llama, :inicio, "bajo", _}, 1000
    Task.await_many([ocupa, b, a])

    niveles = lineas(ctx.registro, 3) |> Enum.map(& &1["nivel"]) |> Enum.sort()
    assert niveles == ["alto", "bajo", "bajo"]
  end

  test "si el cliente se va, el turno sigue ocupado hasta que llama-swap termina", ctx do
    llama = falso(fichas: 5, retardo: 60)
    url = wicker(ctx, llama, :alto)
    %URI{port: puerto} = URI.parse(url)

    {:ok, s} = :gen_tcp.connect(~c"127.0.0.1", puerto, [:binary, active: false])
    c = cuerpo("uno", true)

    :ok =
      :gen_tcp.send(s, [
        "POST /v1/chat/completions HTTP/1.1\r\nhost: wicker\r\ncontent-type: application/json\r\n",
        "content-length: #{byte_size(c)}\r\n\r\n",
        c
      ])

    {:ok, _} = :gen_tcp.recv(s, 0, 2000)
    :ok = :gen_tcp.close(s)

    dos = Task.async(fn -> pedir(url, "dos") end)
    refute_receive {:llama, :inicio, "dos", _}, 100
    assert_receive {:llama, :fin, "uno"}, 2000
    assert_receive {:llama, :inicio, "dos", _}, 2000
    Task.await(dos)

    # Solo "uno" perdió a su cliente; las dos generaron sus 5 fichas completas.
    lineas = lineas(ctx.registro, 2)
    assert Enum.map(lineas, & &1["cliente_cerrado"]) |> Enum.sort() == [false, true]
    assert Enum.all?(lineas, &(&1["fichas_salida"] == 5))
  end

  test "RF-07: el registro tiene los números pero no el texto de los mensajes", ctx do
    url = wicker(ctx, falso(fichas: 3), :alto)
    secreto = "zanahoria-secreta-123"

    assert texto(pedir(url, secreto)) =~ secreto
    assert texto(pedir(url, secreto, stream: false)) =~ secreto

    # La tarea anota al terminar, así que el orden de las líneas no está garantizado.
    lineas = lineas(ctx.registro, 2)
    refute File.read!(ctx.registro) =~ secreto

    for l <- lineas do
      assert %{"nivel" => "alto", "modelo" => "principal", "estado" => 200} = l
      assert l["cliente_cerrado"] == false
      assert is_float(l["espera_s"]) and is_float(l["primera_s"])
    end

    # Con streaming salen de `timings` (3 fichas); sin streaming, de `usage` (2).
    fichas = lineas |> Enum.map(&{&1["fichas_entrada"], &1["fichas_salida"]}) |> Enum.sort()
    assert fichas == [{7, 2}, {7, 3}]
  end

  test "/v1/models responde aunque el turno esté ocupado", ctx do
    url = wicker(ctx, falso(), :bajo)
    :ok = Turno.pedir(ctx.turno, :alto)

    {:ok, r} =
      Finch.build(:get, url <> "/v1/models") |> Finch.request(Wicker.Finch, receive_timeout: 1000)

    assert r.status == 200
    assert r.body =~ "principal"
  end

  test "con llama-swap caído responde 502 y suelta el turno", ctx do
    url = wicker(ctx, "http://127.0.0.1:1", :alto)

    assert pedir(url, "hola", stream: false).status == 502
    assert Turno.pedir(ctx.turno, :bajo) == :ok
  end

  # Lo que manda llama-swap v264 cuando descargan el modelo que alguien esperaba.
  @descargado {500, "unspecific error: group: model unloaded"}

  test "si descargan el modelo mientras carga, 503 con Retry-After en vez del 500", ctx do
    url = wicker(ctx, falso(error: @descargado), :medio)

    for stream <- [false, true] do
      r = pedir(url, "carga", stream: stream)
      assert r.status == 503 and reintento(r) == "60"
      assert %{"error" => %{"type" => "wicker"}} = JSON.decode!(texto(r))
    end

    assert [%{"estado" => 503, "rechazo" => "descargado"}, _] = lineas(ctx.registro, 2)
    # Soltó el turno.
    assert Turno.pedir(ctx.turno, :alto, 500) == :ok
  end

  test "cualquier otro 500 de llama-swap pasa tal cual", ctx do
    llama = falso(error: {500, "unspecific error: otra cosa"})
    via = pedir(wicker(ctx, llama, :medio), "falla", stream: false)

    assert via.status == 500 and texto(via) == texto(pedir(llama, "falla", stream: false))
    assert List.keyfind(via.cabeceras, "retry-after", 0) == nil
    assert [%{"estado" => 500} = l] = lineas(ctx.registro, 1)
    refute Map.has_key?(l, "rechazo")
  end

  test "un 500 sin cuerpo también llega", ctx do
    vacio = escuchar(fn conn, _ -> Plug.Conn.send_resp(conn, 500, "") end)
    assert pedir(wicker(ctx, vacio, :medio), "nada", stream: false).status == 500
  end

  # Lo que hace falta para no pasar el límite de Cloudflare hasta el primer byte.
  describe "latido detrás de Cloudflare" do
    @comentario ": esperando\n\n"

    defp por_cloudflare(url, etiqueta, opts \\ []),
      do: pedir(url, etiqueta, [cabeceras: [{"cf-ray", "prueba"}]] ++ opts)

    # Con el turno ocupado durante varios latidos.
    defp tras_la_fila(ctx, pedir) do
      :ok = Turno.pedir(ctx.turno, :alto)
      t = Task.async(pedir)
      espera_fila(ctx.turno, 1)
      Process.sleep(150)
      :ok = Turno.soltar(ctx.turno)
      Task.await(t)
    end

    test "con streaming, comentarios mientras espera y luego los eventos idénticos", ctx do
      llama = falso()
      url = wicker(ctx, llama, :alto, latido: 30)
      r = tras_la_fila(ctx, fn -> por_cloudflare(url, "hola") end)

      assert r.status == 200
      assert {_, "text/event-stream" <> _} = List.keyfind(r.cabeceras, "content-type", 0)
      assert [{ms, @comentario}, {_, @comentario} | _] = r.pedazos
      assert ms < 150
      assert String.replace(texto(r), @comentario, "") == texto(pedir(llama, "hola"))
      assert [%{"estado" => 200, "fichas_salida" => 3}] = lineas(ctx.registro, 1)
    end

    test "sin streaming, líneas vacías antes del JSON de siempre", ctx do
      llama = falso()
      url = wicker(ctx, llama, :alto, latido: 30)
      r = tras_la_fila(ctx, fn -> por_cloudflare(url, "hola", stream: false) end)

      assert r.status == 200
      assert {_, "application/json" <> _} = List.keyfind(r.cabeceras, "content-type", 0)
      assert "\n\n" <> _ = texto(r)
      assert String.trim_leading(texto(r)) == texto(pedir(llama, "hola", stream: false))
    end

    test "un cliente directo no recibe latidos y conserva el código real", ctx do
      url = wicker(ctx, falso(error: @descargado), :alto, latido: 30)
      r = tras_la_fila(ctx, fn -> pedir(url, "hola") end)
      assert r.status == 503 and reintento(r) == "60"
    end

    test "un rechazo antes del primer latido conserva su código y su Retry-After", ctx do
      url = wicker(ctx, falso(), :bajo, latido: 2000, modelos: ["principal"], espera_max: 50)
      :ok = Turno.pedir(ctx.turno, :alto)
      r = por_cloudflare(url, "hola")
      assert r.status == 503 and reintento(r) == "30"
    end

    test "después de un latido, el error va en el cuerpo con su código", ctx do
      casos = [
        {falso(error: @descargado), 503},
        {falso(error: {400, "no cabe"}), 400},
        {"http://127.0.0.1:1", 502}
      ]

      for {llama, codigo} <- casos, stream <- [true, false] do
        url = wicker(ctx, llama, :alto, latido: 30)
        r = tras_la_fila(ctx, fn -> por_cloudflare(url, "hola", stream: stream) end)
        assert r.status == 200

        json =
          if stream do
            assert "data: " <> json = String.replace(texto(r), @comentario, "")
            assert String.ends_with?(json, "\n\n")
            json
          else
            texto(r)
          end

        assert %{"error" => %{"code" => ^codigo, "message" => _}} = JSON.decode!(json)
      end

      # En el registro queda lo que pasó, no el 200 que ya se había mandado.
      estados = for l <- lineas(ctx.registro, 6), do: l["estado"]
      assert Enum.sort(estados) == [400, 400, 503, 503, "error", "error"]
      assert Turno.pedir(ctx.turno, :alto, 500) == :ok
    end

    test "en una pausa a media respuesta también hay latidos, entre eventos", ctx do
      llama = falso(fichas: 3, retardo: 120)
      r = por_cloudflare(wicker(ctx, llama, :alto, latido: 40), "hola")

      assert texto(r) =~ ~r/data: .*\n\n: esperando\n\n/
      assert String.replace(texto(r), @comentario, "") == texto(pedir(llama, "hola"))
    end

    test "nunca pasa más de un latido sin bytes, aunque las cabeceras lleguen a media espera",
         ctx do
      # Late a los 200; a los 350 llegan las cabeceras de llama-swap, y la primera ficha a los 950.
      url = wicker(ctx, falso(fichas: 1, retardo: 600), :alto, latido: 200)
      :ok = Turno.pedir(ctx.turno, :alto)
      t = Task.async(fn -> por_cloudflare(url, "hola") end)
      Process.sleep(350)
      :ok = Turno.soltar(ctx.turno)

      tiempos = [0 | Enum.map(Task.await(t).pedazos, &elem(&1, 0))]
      huecos = Enum.zip_with(tl(tiempos), tiempos, &-/2)
      assert Enum.max(huecos) < 300, "huecos de #{inspect(huecos)} ms"
    end

    test "un latido nunca cae dentro de un evento o de un JSON a medias", ctx do
      a_medias =
        escuchar(fn conn, _ ->
          conn = Plug.Conn.send_chunked(conn, 200)
          {:ok, conn} = Plug.Conn.chunk(conn, ~s(data: {"a":))
          Process.sleep(120)
          {:ok, conn} = Plug.Conn.chunk(conn, "1}\n\n")
          conn
        end)

      url = wicker(ctx, a_medias, :alto, latido: 30)

      for stream <- [true, false],
          do: assert(texto(por_cloudflare(url, "x", stream: stream)) =~ ~s(data: {"a":1}\n\n))
    end

    test "si el cliente se va entre latidos, el turno espera a que llama-swap termine", ctx do
      url = wicker(ctx, falso(fichas: 5, retardo: 60), :alto, latido: 20)
      :ok = Turno.pedir(ctx.turno, :alto)

      {:ok, s} =
        :gen_tcp.connect(~c"127.0.0.1", URI.parse(url).port, [:binary, active: false])

      c = cuerpo("uno", true)

      :ok =
        :gen_tcp.send(s, [
          "POST /v1/chat/completions HTTP/1.1\r\nhost: wicker\r\ncf-ray: prueba\r\n",
          "content-type: application/json\r\ncontent-length: #{byte_size(c)}\r\n\r\n",
          c
        ])

      {:ok, _} = :gen_tcp.recv(s, 0, 2000)
      :ok = :gen_tcp.close(s)
      Process.sleep(100)
      :ok = Turno.soltar(ctx.turno)

      assert_receive {:llama, :inicio, "uno", _}, 1000
      dos = Task.async(fn -> pedir(url, "dos") end)
      refute_receive {:llama, :inicio, "dos", _}, 100
      assert_receive {:llama, :fin, "uno"}, 2000
      assert Task.await(dos).status == 200

      assert [true, false] == for(l <- lineas(ctx.registro, 2), do: l["cliente_cerrado"])
    end
  end

  test "una ruta que Wicker no atiende da 404 sin tocar llama-swap", ctx do
    url = wicker(ctx, falso(), :alto)

    {:ok, r} =
      Finch.build(:post, url <> "/v1/embeddings", [], "{}") |> Finch.request(Wicker.Finch)

    assert r.status == 404
    refute_received {:llama, _, _, _}
  end

  test "con llave propia, Wicker reemplaza la del cliente; sin ella, la deja pasar", ctx do
    llama = falso()
    cliente = [cabeceras: [{"authorization", "Bearer del-cliente"}], stream: false]

    pedir(wicker(ctx, llama, :alto, llave: "de-wicker"), "con", cliente)
    assert_receive {:llama, :inicio, "con", ["Bearer de-wicker"]}, 1000

    pedir(wicker(ctx, llama, :alto), "sin", cliente)
    assert_receive {:llama, :inicio, "sin", ["Bearer del-cliente"]}, 1000
  end

  test "RF-03: la entrada con tope acota las fichas y respeta un pedido menor", ctx do
    llama = falso()
    url = wicker(ctx, llama, :bajo, tope: 100)
    fichas = fn p -> Map.take(p, ~w(max_tokens max_completion_tokens n_predict)) end
    todas = fn n -> %{"max_tokens" => n, "max_completion_tokens" => n, "n_predict" => n} end

    pedir(url, "sin", stream: false)
    assert_receive {:llama, :cuerpo, "sin", p}, 1000
    assert fichas.(p) == todas.(100)

    pedir(url, "menos", stream: false, extra: %{max_tokens: 50})
    assert_receive {:llama, :cuerpo, "menos", p}, 1000
    assert fichas.(p) == todas.(50)

    # llama-server lee `n_predict` antes que `max_tokens`: no sirve para brincarse el tope.
    pedir(url, "brinco", stream: false, extra: %{max_tokens: 10, n_predict: 5000})
    assert_receive {:llama, :cuerpo, "brinco", p}, 1000
    assert fichas.(p) == todas.(10)

    pedir(url, "infinito", stream: false, extra: %{n_predict: -1})
    assert_receive {:llama, :cuerpo, "infinito", p}, 1000
    assert fichas.(p) == todas.(100)
  end

  test "sin tope, el cuerpo llega tal cual", ctx do
    url = wicker(ctx, falso(), :alto)

    pedir(url, "alto", stream: false, extra: %{n_predict: -1})
    assert_receive {:llama, :cuerpo, "alto", p}, 1000
    assert p["n_predict"] == -1
    refute Map.has_key?(p, "max_tokens")
  end

  # Entrada baja como en producción: lista blanca y, si se pide, espera acotada.
  defp baja(ctx, llama, extra \\ []),
    do: wicker(ctx, llama, :bajo, [modelos: ["principal"]] ++ extra)

  defp reintento(r), do: List.keyfind(r.cabeceras, "retry-after", 0) |> elem(1)

  test "RF-05: con la marcha en ninguna, lo bajo da 503 al momento aunque haya fila", ctx do
    url = baja(ctx, falso(horno: fn -> {"ninguna", []} end))
    :ok = Turno.pedir(ctx.turno, :alto)

    {ms, r} = :timer.tc(fn -> pedir(url, "hola", stream: false) end, :millisecond)
    assert r.status == 503 and reintento(r) == "60"
    assert ms < 1000
    refute_received {:llama, :inicio, _, _}

    assert [%{"estado" => 503, "rechazo" => "apagado", "nivel" => "bajo"}] =
             lineas(ctx.registro, 1)
  end

  test "RF-05: un bajo no carga su modelo si otro ocupa la GPU; con la GPU vacía, sí", ctx do
    r = pedir(baja(ctx, falso(horno: fn -> {"alta", ["qwen"]} end)), "saca", stream: false)
    assert r.status == 503 and reintento(r) == "30"
    refute_received {:llama, :inicio, "saca", _}

    assert pedir(baja(ctx, falso(horno: fn -> {"alta", []} end)), "vacia", stream: false).status ==
             200

    assert pedir(baja(ctx, falso(horno: fn -> {"media", ["qwen"]} end)), "media", stream: false).status ==
             200
  end

  test "RF-05: un modelo que corre solo en CPU no ocupa la GPU", ctx do
    casos = [
      {"alta", ["embeddings"], 200},
      {"media", ["embeddings"], 200},
      {"alta", ["embeddings", "bonsai"], 200},
      {"alta", ["embeddings", "qwen"], 503},
      {"ninguna", ["embeddings"], 503}
    ]

    for {marcha, cargados, esperado} <- casos do
      url = baja(ctx, falso(horno: fn -> {marcha, cargados} end))

      assert {marcha, cargados, pedir(url, "x", stream: false).status} ==
               {marcha, cargados, esperado}
    end
  end

  # Lo de producción: en `alta`, si ya está cargado Qwen (con o sin su proyector de imágenes),
  # atiende él lo que pide `principal`.
  @relevo [{"alta", "principal", "qwen"}, {"alta", "principal", "vision"}]

  test "RF-05: con el relevo cargado, un bajo lo usa en vez de recibir 503", ctx do
    url = baja(ctx, falso(horno: fn -> {"alta", ["qwen"]} end), relevo: @relevo, tope: 50)

    assert pedir(url, "hola", stream: false).status == 200
    # Pide lo que ya está cargado, así que no saca a nadie; lo demás de la petición no cambia.
    assert_received {:llama, :cuerpo, "hola", %{"model" => "qwen", "max_tokens" => 50}}
    assert [%{"modelo" => "principal", "relevo" => "qwen"}] = lineas(ctx.registro, 1)
  end

  test "RF-05: el relevo solo vale en su marcha y con ese modelo cargado", ctx do
    casos = [
      # En `media` se va a descargar Bonsai para un juego: usarlo lo retrasaría.
      {"media", ["bonsai"], 503},
      # Ahí `vision` atendería, pero solo es relevo en `alta`.
      {"media", ["vision"], 503},
      {"alta", ["abliterado"], 503},
      {"ninguna", ["qwen"], 503},
      {"alta", ["bonsai"], 200},
      {"alta", [], 200},
      {"alta", ["whisper", "vision"], 200}
    ]

    for {marcha, cargados, esperado} <- casos do
      url = baja(ctx, falso(horno: fn -> {marcha, cargados} end), relevo: @relevo)

      assert {marcha, cargados, pedir(url, "x", stream: false).status} ==
               {marcha, cargados, esperado}
    end

    # Sin relevo pide `principal`, como siempre.
    assert_received {:llama, :cuerpo, "x", %{"model" => "principal"}}
    assert_received {:llama, :cuerpo, "x", %{"model" => "principal"}}
    assert_received {:llama, :cuerpo, "x", %{"model" => "vision"}}
    refute_received {:llama, :cuerpo, "x", _}
  end

  test "RF-05: el relevo se decide con lo cargado al tomar el turno", ctx do
    {:ok, horno} = Agent.start_link(fn -> {"alta", ["bonsai"]} end)
    url = baja(ctx, falso(horno: fn -> Agent.get(horno, & &1) end), relevo: @relevo)
    :ok = Turno.pedir(ctx.turno, :alto)
    t = Task.async(fn -> pedir(url, "tarde", stream: false) end)
    espera_fila(ctx.turno, 1)
    Agent.update(horno, fn _ -> {"alta", ["qwen"]} end)
    :ok = Turno.soltar(ctx.turno)

    assert Task.await(t).status == 200
    assert_received {:llama, :cuerpo, "tarde", %{"model" => "qwen"}}
  end

  @tag paciencia: 50
  test "una tanda continua de nivel medio con otro modelo no deja fuera a un bajo", ctx do
    llama = falso(fichas: 1, retardo: 60, horno: fn -> {"alta", ["qwen"]} end)
    medio = wicker(ctx, llama, :medio)
    bajo = baja(ctx, llama, relevo: @relevo, espera_max: 600)

    # Como un trabajo por lotes: la siguiente petición sale en cuanto termina la anterior.
    tanda =
      Task.async(fn ->
        for _ <- 1..15, do: pedir(medio, "tanda", extra: %{model: "qwen"}).status
      end)

    assert_receive {:llama, :inicio, "tanda", _}, 1000
    assert pedir(bajo, "externo", stream: false).status == 200
    assert Task.yield(tanda, 0) == nil, "la tanda ya había terminado: la prueba no dice nada"
    assert Enum.uniq(Task.await(tanda)) == [200]
  end

  test "RF-05: polymath sigue su pin de la marcha, como principal", ctx do
    pedir_poly = fn horno, etiqueta ->
      url = wicker(ctx, falso(horno: horno), :bajo, modelos: ["principal", "polymath"])
      pedir(url, etiqueta, stream: false, extra: %{model: "polymath"})
    end

    # Con Bonsai cargado (lo de Remi) no lo saca; con la GPU vacía o ya cargado, entra.
    assert pedir_poly.(fn -> {"alta", ["bonsai"]} end, "saca").status == 503
    assert pedir_poly.(fn -> {"alta", []} end, "vacia").status == 200
    assert pedir_poly.(fn -> {"media", ["abliterado-32k"]} end, "cargado").status == 200
    # En ninguna no carga nada aunque la GPU esté vacía.
    r = pedir_poly.(fn -> {"ninguna", []} end, "juego")
    assert r.status == 503 and reintento(r) == "60"
    refute_received {:llama, :inicio, "saca", _}
    refute_received {:llama, :inicio, "juego", _}
  end

  test "RF-05: el horno se revisa otra vez al tomar el turno", ctx do
    {:ok, horno} = Agent.start_link(fn -> {"alta", ["bonsai"]} end)
    url = baja(ctx, falso(horno: fn -> Agent.get(horno, & &1) end))
    :ok = Turno.pedir(ctx.turno, :alto)

    t = Task.async(fn -> pedir(url, "tarde", stream: false) end)
    espera_fila(ctx.turno, 1)
    Agent.update(horno, fn _ -> {"ninguna", []} end)
    :ok = Turno.soltar(ctx.turno)

    assert Task.await(t).status == 503
    refute_received {:llama, :inicio, "tarde", _}
    # Soltó el turno al rechazar.
    assert Turno.pedir(ctx.turno, :alto, 500) == :ok
  end

  test "la entrada baja rechaza modelos fuera de su lista y solo los muestra a ellos", ctx do
    url = baja(ctx, falso())

    r = pedir(url, "otro", stream: false, extra: %{model: "qwen"})
    assert r.status == 403
    refute_received {:llama, :horno}

    {:ok, m} = Finch.build(:get, url <> "/v1/models") |> Finch.request(Wicker.Finch)
    assert JSON.decode!(m.body)["data"] |> Enum.map(& &1["id"]) == ["principal"]
  end

  test "RF-04: un bajo que espera de más recibe 503 con Retry-After y no se queda el turno",
       ctx do
    url = baja(ctx, falso(), espera_max: 100)
    :ok = Turno.pedir(ctx.turno, :alto)

    {ms, r} = :timer.tc(fn -> pedir(url, "paciente", stream: false) end, :millisecond)
    assert r.status == 503 and reintento(r) == "30"
    assert ms >= 100 and ms < 1000
    assert [%{"rechazo" => "espera"}] = lineas(ctx.registro, 1)
    espera_fila(ctx.turno, 0)
  end

  # Un Wicker.Clientes con su archivo: llave en claro solo aquí.
  defp clientes(lista) do
    lista
    |> Enum.map(fn {llave, c} -> Map.put(c, :sha256, Wicker.Clientes.hash(llave)) end)
    |> clientes_en_archivo()
  end

  defp con_llave(llave, opts \\ []),
    do: opts ++ [cabeceras: [{"authorization", "Bearer " <> llave}], stream: false]

  defp modelos_con(url, llave) do
    Finch.build(:get, url <> "/v1/models", [{"authorization", "Bearer " <> llave}])
    |> Finch.request(Wicker.Finch)
  end

  test "RF-01: una llave inventada o ausente da 401 y llama-swap no ve nada", ctx do
    url =
      wicker(ctx, falso(), :alto,
        llave: "de-wicker",
        clientes: clientes(%{"buena" => %{nombre: "a", nivel: :alto}})
      )

    assert {:ok, %{status: 401}} = modelos_con(url, "inventada")
    assert pedir(url, "sin", stream: false).status == 401
    assert pedir(url, "mala", con_llave("inventada")).status == 401
    refute_receive {:llama, _, _, _}, 100
    refute_received {:llama, :horno}

    assert pedir(url, "buena", con_llave("buena")).status == 200
    # Hacia llama-swap va la llave de Wicker, no la del cliente.
    assert_receive {:llama, :inicio, "buena", ["Bearer de-wicker"]}, 1000
    assert [%{"cliente" => "a", "nivel" => "alto"}] = lineas(ctx.registro, 1)
  end

  test "RF-01: el nivel es el menor entre la llave y la entrada", ctx do
    llama = falso()

    cs =
      clientes(%{"alta" => %{nombre: "a", nivel: :alto}, "baja" => %{nombre: "b", nivel: :bajo}})

    niveles = %{bajo: %{modelos: ["principal"]}}
    opts = [llave: "de-wicker", clientes: cs, niveles: niveles]
    puerta_alta = wicker(ctx, llama, :alto, opts)
    puerta_baja = wicker(ctx, llama, :bajo, opts)

    # Una llave baja por la entrada alta lleva las restricciones de lo bajo.
    assert pedir(puerta_alta, "b", con_llave("baja", extra: %{model: "qwen"})).status == 403
    {:ok, m} = modelos_con(puerta_alta, "baja")
    assert JSON.decode!(m.body)["data"] |> Enum.map(& &1["id"]) == ["principal"]

    # Una llave alta por la entrada baja va como baja; por la alta, como alta.
    assert pedir(puerta_baja, "a", con_llave("alta", extra: %{model: "qwen"})).status == 403
    assert pedir(puerta_alta, "a", con_llave("alta", extra: %{model: "qwen"})).status == 200

    assert lineas(ctx.registro, 3) |> Enum.map(&{&1["cliente"], &1["nivel"]}) |> Enum.sort() ==
             [{"a", "alto"}, {"a", "bajo"}, {"b", "bajo"}]
  end

  test "RF-06: al pasarse de la cuota por minuto o por día, 429 con Retry-After", ctx do
    llama = falso(fichas: 3)

    cs =
      clientes(%{
        "rapida" => %{nombre: "r", nivel: :alto, por_minuto: 1},
        "gastona" => %{nombre: "g", nivel: :alto, fichas_dia: 3}
      })

    url = wicker(ctx, llama, :alto, llave: "w", clientes: cs)

    assert pedir(url, "r1", con_llave("rapida")).status == 200
    r = pedir(url, "r2", con_llave("rapida"))
    assert r.status == 429
    assert String.to_integer(reintento(r)) in 1..60

    # Las fichas se suman al terminar: la primera pasa y gasta las 3 del día.
    assert pedir(url, "g1", con_llave("gastona", stream: true)).status == 200
    lineas(ctx.registro, 2)
    r = pedir(url, "g2", con_llave("gastona"))
    assert r.status == 429
    assert String.to_integer(reintento(r)) in 1..86_400

    refute_received {:llama, :inicio, "r2", _}
    refute_received {:llama, :inicio, "g2", _}
    rechazos = lineas(ctx.registro, 4) |> Enum.map(& &1["rechazo"]) |> Enum.reject(&is_nil/1)
    assert Enum.sort(rechazos) == ["cuota_dia", "cuota_minuto"]
  end

  test "RNF-01: Wicker suma menos de 50 ms a la primera ficha", ctx do
    llama = falso(fichas: 1)
    url = wicker(ctx, llama, :alto)

    mediana = fn base ->
      Enum.map(1..20, fn _ -> pedir(base, "x").pedazos |> hd() |> elem(0) end)
      |> Enum.sort()
      |> Enum.at(10)
    end

    # Calienta las conexiones de los dos lados antes de medir.
    mediana.(llama) && mediana.(url)
    directo = mediana.(llama)
    via = mediana.(url)

    IO.puts("\nRNF-01: primera ficha directo #{directo} ms, por Wicker #{via} ms")
    assert via - directo < 50
  end
end
