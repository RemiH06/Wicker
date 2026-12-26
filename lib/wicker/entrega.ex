defmodule Wicker.Entrega do
  @moduledoc """
  Página de entrega única (iteración 4d). Se publica por el túnel en una ruta `/entrega` detrás de
  una app de Access con login por correo; Wicker toma el correo del JWT verificado
  (`Wicker.Access`), nunca de un encabezado suelto.

  - `GET /entrega`: si ese correo tiene una orden pendiente (`Wicker.Entregas`), un botón para
    verla; si no, que pida otra. Un GET no consume nada: una recarga o una precarga del navegador
    no queman la entrega.
  - `POST /entrega`: crea el cliente y muestra la base de la API y la llave, una sola vez. Si la
    orden trae token de Access, también `settings.json` y `.env` de Qwen Code listos. Una llave con
    floppy dice qué contesta y, en vez de Qwen Code (que vive del `system`, el historial y las
    herramientas que esa llave ignora), da los dos encabezados de Access sueltos.

  El POST exige `Origin` del mismo sitio. Todas las respuestas van con `no-store` y una CSP que
  solo permite el `<style>` de la página. Sin JavaScript.
  """
  use Plug.Router, copy_opts_to_assign: :entrega
  require Logger

  alias Wicker.{Access, Entregas, Floppy}

  plug :cabeceras
  plug :identificar
  plug :match
  plug :dispatch

  @estilo """
  body{font:16px/1.5 system-ui,sans-serif;margin:0;padding:24px 16px;background:#f6f3ee;color:#1f1b16}
  main{max-width:46rem;margin:0 auto}h1{font-size:1.5rem}h2{font-size:1.15rem;margin-top:2rem}
  textarea,input{width:100%;box-sizing:border-box;font:14px/1.4 ui-monospace,monospace;padding:8px;
  border:1px solid #8a7f72;border-radius:6px;background:#fff;color:#1f1b16}
  button,a.boton{display:inline-block;font:inherit;padding:10px 16px;border-radius:6px;border:0;
  background:#6b3e1e;color:#fff;text-decoration:none;cursor:pointer;margin:8px 8px 0 0}
  .aviso{background:#fff4d6;border-left:4px solid #a86b00;padding:8px 12px}code{font-size:.95em}
  @media (prefers-color-scheme:dark){body{background:#1c1915;color:#eee6dc}
  textarea,input{background:#2a251f;color:#eee6dc;border-color:#8a7f72}.aviso{background:#3a2f17}}
  """
  @csp "default-src 'none'; style-src 'sha256-#{Base.encode64(:crypto.hash(:sha256, @estilo))}'; " <>
         "form-action 'self'; frame-ancestors 'none'; base-uri 'none'"

  @impl true
  def init(opts) do
    %{access: _, equipo: _, aud: _, entregas: _, api: api} =
      o = Map.merge(%{niveles: %{}}, Map.new(opts))

    unless is_binary(api) and String.starts_with?(api, "https://"),
      do: raise(ArgumentError, "WICKER_ENTREGA_API debe ser una URL https://")

    %{o | api: String.trim_trailing(api, "/")}
  end

  get "/entrega" do
    o = conn.assigns.entrega

    case Entregas.pendiente(o.entregas, conn.assigns.correo) do
      nil -> sin_entrega(conn)
      orden -> pagina(conn, 200, "Tu acceso", aviso_previo(orden))
    end
  end

  post "/entrega" do
    o = conn.assigns.entrega

    cond do
      get_req_header(conn, "origin") != ["https://" <> conn.host] ->
        pagina(
          conn,
          403,
          "No se pudo",
          "<p>Abre la página desde su dirección y usa el botón.</p>"
        )

      true ->
        case Entregas.entregar(o.entregas, conn.assigns.correo) do
          {:ok, llave, orden} ->
            pagina(conn, 200, "Tu acceso", datos(llave, orden, o))

          {:error, :no_hay} ->
            sin_entrega(conn)

          {:error, motivo} ->
            Logger.warning("entrega fallida: #{motivo}")

            pagina(
              conn,
              500,
              "No se pudo",
              "<p>No se pudo preparar tu acceso. Avisa a quien te lo dio; tu entrega sigue pendiente.</p>"
            )
        end
    end
  end

  match _ do
    pagina(conn, 404, "No existe", "<p>Aquí no hay nada.</p>")
  end

  defp cabeceras(conn, _) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("content-security-policy", @csp)
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("x-frame-options", "DENY")
    |> put_resp_header("referrer-policy", "no-referrer")
  end

  defp identificar(conn, _) do
    jwt = List.first(get_req_header(conn, "cf-access-jwt-assertion"))

    case Access.verificar(jwt, conn.assigns.entrega) do
      {:ok, correo} ->
        assign(conn, :correo, correo)

      {:error, motivo} ->
        Logger.info("entrega sin sesión válida: #{motivo}")

        conn
        |> pagina(403, "Inicia sesión", "<p>Entra a esta página desde su dirección pública.</p>")
        |> halt()
    end
  end

  defp sin_entrega(conn) do
    pagina(
      conn,
      200,
      "Sin entrega pendiente",
      "<p>No hay una entrega pendiente para #{e(conn.assigns.correo)}. Si ya la abriste, ya no " <>
        "se puede volver a ver: pide otra a quien te dio acceso.</p>"
    )
  end

  defp aviso_previo(orden) do
    caduca =
      orden.caduca
      |> DateTime.from_unix!()
      |> DateTime.add(-6 * 3600)
      |> Calendar.strftime("%d/%m %H:%M")

    """
    <p>Hay un acceso preparado para #{e(orden.correo)}. Se muestra <strong>una sola vez</strong>:
    ten a la mano dónde guardarlo antes de abrirlo. Si no lo abres, caduca el #{caduca}
    (hora de Guadalajara).</p>
    <form method="post" action="/entrega"><button type="submit">Ver mi acceso</button></form>
    """
  end

  defp datos(llave, orden, o) do
    floppy = orden["floppy"]
    del_nivel = get_in(o.niveles, [orden["nivel"], :modelos]) || ["principal"]
    modelos = if floppy, do: Floppy.modelos(), else: del_nivel

    base = """
    <p class="aviso">Esta página no se puede volver a abrir. Guarda la llave ahora en un lugar
    privado (un gestor de contraseñas). Si se pierde o se filtra, pide que la revoquen y te den otra.</p>
    <h2>Para cualquier cliente compatible con OpenAI</h2>
    <label for="api">Base de la API</label>
    <input id="api" readonly value="#{e(o.api)}">
    <label for="llave">Llave (va como <code>Authorization: Bearer</code>)</label>
    <input id="llave" readonly value="#{e(llave)}">
    <p>Modelos: #{Enum.map_join(modelos, ", ", &"<code>#{e(&1)}</code>")}.</p>
    """

    con_access = orden["access_id"]

    cond do
      floppy && con_access -> base <> citas(floppy) <> encabezados(orden)
      floppy -> base <> citas(floppy)
      con_access -> base <> qwen(llave, orden, modelos, o)
      true -> base
    end
  end

  defp citas(floppy) do
    """
    <h2>Qué contesta esta llave</h2>
    <p>Solo citas textuales de la colección <code>#{e(floppy)}</code>, con su ubicación, o
    «No encontrado». No es un chat: cada pregunta se contesta sola, sin las anteriores, y se ignoran
    las instrucciones de sistema y las herramientas.</p>
    <p>Cada cita existe en la colección, pero eso no garantiza que conteste tu pregunta: léela
    antes de darla por buena.</p>
    """
  end

  defp encabezados(orden) do
    """
    <h2>Token de Access</h2>
    <p>Además de la llave, esta API pide estos dos encabezados en cada petición. Guárdalos igual que
    la llave.</p>
    <label for="access-id"><code>CF-Access-Client-Id</code></label>
    <input id="access-id" readonly value="#{e(orden["access_id"])}">
    <label for="access-secreto"><code>CF-Access-Client-Secret</code></label>
    <input id="access-secreto" readonly value="#{e(orden["access_secreto"])}">
    """
  end

  defp qwen(llave, orden, modelos, o) do
    settings = qwen_settings(orden, modelos, o) |> JSON.encode!() |> formatear()
    env = "WICKER_API_KEY=#{llave}\n"

    """
    <h2>Qwen Code</h2>
    <p>Además de la llave, esta API pide un token de Access, que ya va dentro de
    <code>settings.json</code>. Guarda los dos archivos en la carpeta <code>.qwen</code> de tu
    usuario: <code>~/.qwen/settings.json</code> y <code>~/.qwen/.env</code>. Si el navegador le
    cambia el nombre al segundo, renómbralo a <code>.env</code>.</p>
    <label for="settings">settings.json</label>
    <textarea id="settings" readonly rows="16">#{e(settings)}</textarea>
    <a class="boton" download="settings.json" href="#{datos_uri("application/json", settings)}">Descargar settings.json</a>
    <label for="env">.env</label>
    <textarea id="env" readonly rows="2">#{e(env)}</textarea>
    <a class="boton" download=".env" href="#{datos_uri("text/plain", env)}">Descargar .env</a>
    """
  end

  @doc false
  def qwen_settings(orden, modelos, o) do
    tope = get_in(o.niveles, [orden["nivel"], :tope])
    muestreo = %{"temperature" => 0.7, "top_p" => 0.8}
    muestreo = if tope, do: Map.put(muestreo, "max_tokens", tope), else: muestreo

    proveedor = fn m ->
      %{
        "id" => m,
        "name" => "Wicker: #{m}",
        "envKey" => "WICKER_API_KEY",
        "baseUrl" => o.api,
        "generationConfig" => %{
          # Wicker contesta algo antes de 90 s, aunque sea el latido (`Wicker.Proxy`); luego, la
          # respuesta puede tardar otro tanto.
          "timeout" => 120_000,
          "streamIdleTimeoutMs" => 90_000,
          "maxRetries" => 2,
          "contextWindowSize" => 32_768,
          "customHeaders" => %{
            "CF-Access-Client-Id" => orden["access_id"],
            "CF-Access-Client-Secret" => orden["access_secreto"]
          },
          "samplingParams" => muestreo
        }
      }
    end

    %{
      "privacy" => %{"usageStatisticsEnabled" => false},
      "telemetry" => %{"enabled" => false},
      "security" => %{"auth" => %{"selectedType" => "openai"}},
      "model" => %{"name" => hd(modelos), "baseUrl" => o.api},
      "modelProviders" => %{"openai" => Enum.map(modelos, proveedor)}
    }
  end

  # JSON legible para pegar a mano: Elixir 1.18 no trae `pretty`, y `:json.format` llega en OTP 27.
  defp formatear(json), do: json |> :json.decode() |> :json.format() |> IO.iodata_to_binary()

  defp datos_uri(tipo, texto), do: "data:#{tipo};charset=utf-8;base64,#{Base.encode64(texto)}"

  defp e(texto), do: texto |> to_string() |> Plug.HTML.html_escape()

  defp pagina(conn, status, titulo, cuerpo) do
    conn
    |> put_resp_content_type("text/html")
    |> send_resp(status, """
    <!doctype html>
    <html lang="es-MX"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <meta name="robots" content="noindex">
    <title>#{titulo}</title><style>#{@estilo}</style></head>
    <body><main><h1>#{titulo}</h1>
    #{cuerpo}
    </main></body></html>
    """)
  end
end
