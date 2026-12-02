defmodule Wicker.TelegramFalso do
  @moduledoc """
  Bot API de Telegram de mentiras. Opciones:

  - `:token`: solo responde en `/bot<token>/...`; otra ruta da 404, como la real.
  - `:updates`: Agent con la lista de updates (se llena con `mandar/4`). `getUpdates` devuelve los
    que tienen `update_id >= offset`; sin ninguno espera 20 ms, para no girar en vacío.
  - `:avisar`: pid que recibe `{:telegram, metodo, params}` por cada llamada que no es `getUpdates`.
  """
  use Plug.Router, copy_opts_to_assign: :falso

  plug :match
  plug :dispatch

  @impl true
  def init(opts), do: Map.new(opts)

  post "/:bot/:metodo" do
    o = conn.assigns.falso

    if bot != "bot" <> o.token do
      send_resp(conn, 404, ~s({"ok":false,"error_code":404}))
    else
      {:ok, cuerpo, conn} = read_body(conn)
      params = JSON.decode!(cuerpo)

      resultado =
        case metodo do
          "getUpdates" ->
            pendientes(o.updates, params["offset"] || 0)

          m ->
            send(o.avisar, {:telegram, m, params})
            true
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, JSON.encode!(%{ok: true, result: resultado}))
    end
  end

  defp pendientes(updates, offset) do
    case Agent.get(updates, fn l -> Enum.filter(l, &(&1["update_id"] >= offset)) end) do
      [] -> Process.sleep(20) && []
      l -> l
    end
  end

  @doc "Forma un mensaje de `de` en un chat privado (o de grupo con `tipo: \"group\"`)."
  def mandar(updates, de, texto, opts \\ []) do
    chat = Keyword.get(opts, :chat, de)
    tipo = Keyword.get(opts, :tipo, "private")
    mensaje = %{"chat" => %{"id" => chat, "type" => tipo}, "from" => %{"id" => de}}
    mensaje = if texto, do: Map.put(mensaje, "text", texto), else: mensaje

    Agent.update(updates, fn l ->
      l ++ [%{"update_id" => length(l) + 1, "message" => mensaje}]
    end)
  end
end
