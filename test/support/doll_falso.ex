defmodule Wicker.DollFalso do
  @moduledoc """
  El servicio de Doll de mentiras, con el contrato de `doll servir` (30.Doll): busca, arma el cuerpo
  del chat y verifica las citas, y nunca llama al modelo. Opciones:

  - `:floppies`: mapa de nombre a texto. La búsqueda trae algo si alguna palabra larga de la
    consulta está en el texto; una cita es real si aparece tal cual.
  - `:avisar`: pid que recibe `{:doll, peticion}`.
  - `:responder`: función que recibe la petición y da `{status, datos}` para contestar otra cosa, o
    nil para seguir normal.

  Es estricto con lo que recibe, como el real: un campo de más o un tipo equivocado es error.
  """
  use Plug.Router, copy_opts_to_assign: :falso

  plug :match
  plug :dispatch

  @campos ~w(floppy consulta salida intento)

  @impl true
  def init(opts),
    do: Map.merge(%{floppies: %{}, avisar: nil, responder: fn _ -> nil end}, Map.new(opts))

  @doc "El cuerpo que el modelo debe recibir tal cual."
  def pedido(consulta, texto, malas \\ []) do
    %{
      "model" => "principal",
      "max_tokens" => 4096,
      "temperature" => 0.2,
      "messages" => [
        %{"role" => "system", "content" => "Contesta solo con los fragmentos."},
        %{"role" => "user", "content" => "#{consulta}\n#{texto}\n#{Enum.join(malas, "\n")}"}
      ],
      "response_format" => %{"type" => "json_schema", "json_schema" => %{"name" => "Citada"}}
    }
  end

  post "/" do
    o = conn.assigns.falso
    {:ok, crudo, conn} = read_body(conn)

    {status, datos} =
      cond do
        get_req_header(conn, "content-type") != ["application/json"] -> {415, %{error: "tipo"}}
        get_req_header(conn, "content-length") == [] -> {411, %{error: "largo"}}
        true -> atender(JSON.decode!(crudo), o)
      end

    conn |> put_resp_content_type("application/json") |> send_resp(status, JSON.encode!(datos))
  end

  defp atender(p, o) do
    if o.avisar, do: send(o.avisar, {:doll, p})
    texto = o.floppies[p["floppy"]]

    cond do
      otra = o.responder.(p) -> otra
      not valida?(p) -> {400, %{error: "mal formada"}}
      texto == nil -> {404, %{error: "No existe el floppy #{p["floppy"]}"}}
      true -> {200, paso(p, texto)}
    end
  end

  defp valida?(p) do
    Map.keys(p) -- @campos == [] and is_binary(p["consulta"]) and p["consulta"] != "" and
      String.length(p["consulta"]) <= 4000 and Map.get(p, "intento", 1) in 1..2
  end

  defp paso(p, texto) do
    palabras = Regex.scan(~r/\p{L}{5,}/u, p["consulta"]) |> List.flatten()

    cond do
      not Enum.any?(palabras, &String.contains?(texto, &1)) -> no_encontrado()
      p["salida"] == nil -> %{pedir: pedido(p["consulta"], texto)}
      true -> verificar(p, texto)
    end
  end

  defp verificar(p, texto) do
    {citas, respuesta} =
      case JSON.decode(p["salida"]) do
        {:ok, %{"citas" => c, "respuesta" => r}} -> {c, r}
        _ -> {[], nil}
      end

    malas = Enum.reject(citas, &String.contains?(texto, &1))

    cond do
      citas != [] and malas == [] ->
        %{
          final: "#{respuesta}\n\n- nota.md:1-1\n  #{Enum.join(citas, "\n  ")}",
          citas: for(c <- citas, do: %{texto: c, ruta: "nota.md", linea_ini: 1, linea_fin: 1}),
          no_encontrado: false
        }

      p["intento"] == 1 ->
        %{pedir: pedido(p["consulta"], texto, malas)}

      true ->
        no_encontrado()
    end
  end

  defp no_encontrado, do: %{final: "No encontrado.", citas: [], no_encontrado: true}
end
