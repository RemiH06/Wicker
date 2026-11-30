defmodule Wicker.LlamaFalso do
  @moduledoc """
  llama-swap de mentiras para las pruebas. Opciones:

  - `:avisar`: pid que recibe `{:llama, :inicio, etiqueta, auth}`, `{:llama, :cuerpo, etiqueta, peticion}`
    y `{:llama, :fin, etiqueta}`.
  - `:fichas` y `:retardo` (ms antes de cada ficha) para el streaming.

  La etiqueta es el contenido del primer mensaje, y cada ficha lo repite: así
  la prueba de RF-07 sabe que el texto pasó por Wicker y puede buscarlo en el log.
  Como llama-server, sigue generando aunque el cliente se haya ido.
  """
  use Plug.Router, copy_opts_to_assign: :falso

  plug :match
  plug :dispatch

  @impl true
  def init(opts), do: Map.merge(%{fichas: 3, retardo: 0, avisar: nil}, Map.new(opts))

  get "/v1/models" do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, ~s({"object":"list","data":[{"id":"principal","object":"model"}]}))
  end

  post "/v1/chat/completions" do
    o = conn.assigns.falso
    {:ok, cuerpo, conn} = read_body(conn)
    peticion = JSON.decode!(cuerpo)
    etiqueta = get_in(peticion, ["messages", Access.at(0), "content"])
    avisar(o, {:llama, :inicio, etiqueta, get_req_header(conn, "authorization")})
    avisar(o, {:llama, :cuerpo, etiqueta, peticion})

    conn =
      if peticion["stream"] do
        conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)

        conn =
          Enum.reduce(1..o.fichas, conn, fn i, conn ->
            Process.sleep(o.retardo)
            evento(conn, %{choices: [%{delta: %{content: "#{etiqueta} #{i} "}}]})
          end)

        conn
        |> evento(%{
          choices: [%{delta: %{}, finish_reason: "stop"}],
          timings: %{prompt_n: 7, predicted_n: o.fichas}
        })
        |> enviar("data: [DONE]\n\n")
      else
        respuesta = %{
          choices: [%{message: %{role: "assistant", content: "eco: #{etiqueta}"}}],
          usage: %{prompt_tokens: 7, completion_tokens: 2}
        }

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, JSON.encode!(respuesta))
      end

    avisar(o, {:llama, :fin, etiqueta})
    conn
  end

  defp evento(conn, datos), do: enviar(conn, "data: #{JSON.encode!(datos)}\n\n")

  # Si Wicker cortó la conexión, se sigue "generando" igual.
  defp enviar(conn, texto) do
    case chunk(conn, texto) do
      {:ok, conn} -> conn
      {:error, _} -> conn
    end
  end

  defp avisar(%{avisar: nil}, _), do: :ok
  defp avisar(%{avisar: pid}, mensaje), do: send(pid, mensaje)
end
