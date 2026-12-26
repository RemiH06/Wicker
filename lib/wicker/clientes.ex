defmodule Wicker.Clientes do
  @moduledoc """
  Clientes y sus llaves (RF-01). El archivo vive fuera del repo y guarda el SHA-256 de cada
  llave, nunca la llave. Es una lista JSON:

      [{"nombre": "baker", "nivel": "alto", "sha256": "<64 hex>"},
       {"nombre": "webui", "nivel": "bajo", "sha256": "<64 hex>",
        "por_minuto": 20, "fichas_dia": 200000},
       {"nombre": "docs", "nivel": "bajo", "sha256": "<64 hex>", "floppy": "docs-iro"}]

  Las cuotas (RF-06) son opcionales: sin ellas no hay límite. Con `floppy` (RF-10), la llave solo
  contesta con esa colección de Doll (`Wicker.Floppy`); sin él, es chat normal. El nombre va en minúsculas, cifras,
  `-` y `_` (hasta 40): termina en el registro y en las rutas de administración.
  Una llave nueva a mano: `k=$(openssl rand -hex 32); printf %s "$k" | sha256sum`.

  SHA-256 sin sal basta porque las llaves son aleatorias de 256 bits: no hay diccionario que
  probar. Buscar por hash tampoco filtra nada por tiempos: comparar hashes no dice nada de la llave.

  Es un proceso: la tabla vive en memoria y la administración la cambia sin reiniciar Wicker
  (`crear/2`, `cambiar/3`, `revocar/2`). Cada cambio pasa por la misma validación que el arranque,
  se escribe al archivo (temporal y `rename`, para que un corte no lo deje a medias) y solo
  entonces cambia la tabla. Por el `rename`, en Docker se monta el directorio y no el archivo: un
  montaje de archivo seguiría viendo el inodo viejo.
  """
  use GenServer

  @campos ~w(nombre nivel sha256 por_minuto fichas_dia floppy)
  @cambiables ~w(nivel por_minuto fichas_dia floppy)
  @nombre ~r/\A[a-z0-9][a-z0-9_-]{0,39}\z/
  # La regla de Doll: con el nombre arma una ruta, así que nada de `..` ni diagonales.
  @floppy ~r/\A\w[\w.-]*\z/u

  def start_link(opts) do
    {nombre, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.fetch!(opts, :ruta), name: nombre)
  end

  @doc "El cliente de esa llave, o nil."
  def buscar(server, llave), do: GenServer.call(server, {:buscar, hash(llave)})

  @doc "Los clientes sin hash, por nombre."
  def listar(server), do: GenServer.call(server, :listar)

  @doc """
  Crea un cliente con una llave nueva. `datos` trae `nombre`, `nivel` y, si acaso, cuotas y
  `floppy`, con llaves de texto como el JSON. Devuelve `{:ok, llave, cliente}`: la llave no se guarda en ningún
  lado y no se puede volver a pedir.
  """
  def crear(server, datos), do: GenServer.call(server, {:crear, datos})

  @doc "`:ok` si `crear/2` aceptaría estos datos ahora, sin crear nada ni escribir."
  def revisar(server, datos), do: GenServer.call(server, {:revisar, datos})

  @doc """
  Cambia `nivel`, `por_minuto`, `fichas_dia` o `floppy`. Una cuota en nil la quita. Un `floppy` en
  nil también, y con eso la llave vuelve a ser de chat normal.
  """
  def cambiar(server, nombre, cambios), do: GenServer.call(server, {:cambiar, nombre, cambios})

  @doc "Borra al cliente: su llave deja de servir en la siguiente petición."
  def revocar(server, nombre), do: GenServer.call(server, {:revocar, nombre})

  @doc "Lee el archivo y devuelve un mapa de hash a cliente. Revienta si algo no cuadra."
  def leer!(ruta), do: ruta |> File.read!() |> JSON.decode!() |> validar!()

  def hash(llave), do: :crypto.hash(:sha256, llave) |> Base.encode16(case: :lower)

  @impl true
  def init(ruta), do: {:ok, %{ruta: ruta, tabla: leer!(ruta)}}

  @impl true
  def handle_call({:buscar, h}, _from, s), do: {:reply, s.tabla[h], s}

  def handle_call(:listar, _from, s),
    do: {:reply, s.tabla |> Map.values() |> Enum.sort_by(& &1.nombre), s}

  def handle_call({:crear, datos}, _from, s) when is_map(datos) do
    llave = :crypto.strong_rand_bytes(32) |> Base.encode16(case: :lower)
    nuevo = datos |> sin_nulos() |> Map.put("sha256", hash(llave))

    case guardar(s, [nuevo | archivo(s.tabla)]) do
      {:ok, s} -> {:reply, {:ok, llave, s.tabla[hash(llave)]}, s}
      error -> {:reply, error, s}
    end
  end

  def handle_call({:revisar, datos}, _from, s) when is_map(datos) do
    nuevo = datos |> sin_nulos() |> Map.put("sha256", hash(:crypto.strong_rand_bytes(32)))
    validar!([nuevo | archivo(s.tabla)])
    {:reply, :ok, s}
  rescue
    e in ArgumentError ->
      {:reply, {:error, String.replace_prefix(e.message, "clientes: ", "")}, s}
  end

  def handle_call({:cambiar, nombre, cambios}, _from, s) when is_map(cambios) do
    sobran = Map.keys(cambios) -- @cambiables

    case Enum.find(s.tabla, fn {_, c} -> c.nombre == nombre end) do
      nil ->
        {:reply, {:error, :no_existe}, s}

      _ when sobran != [] ->
        {:reply, {:error, "solo se cambian #{Enum.join(@cambiables, ", ")}"}, s}

      {sha, c} ->
        cambiado = Map.merge(a_json(sha, c), cambios) |> sin_nulos()

        case guardar(s, [cambiado | archivo(Map.delete(s.tabla, sha))]) do
          {:ok, s} -> {:reply, {:ok, s.tabla[sha]}, s}
          error -> {:reply, error, s}
        end
    end
  end

  def handle_call({:revocar, nombre}, _from, s) do
    case Enum.find(s.tabla, fn {_, c} -> c.nombre == nombre end) do
      nil ->
        {:reply, {:error, :no_existe}, s}

      {sha, _} ->
        case guardar(s, archivo(Map.delete(s.tabla, sha))) do
          {:ok, s} -> {:reply, :ok, s}
          error -> {:reply, error, s}
        end
    end
  end

  # `crear` o `cambiar` con algo que no es un mapa.
  def handle_call(_otro, _from, s), do: {:reply, {:error, "se esperaba un objeto JSON"}, s}

  # Valida la lista completa como al arrancar, la escribe y solo entonces la toma.
  defp guardar(s, lista) do
    tabla = validar!(lista)
    temporal = s.ruta <> ".tmp"
    contenido = lista |> Enum.sort_by(& &1["nombre"]) |> JSON.encode!()

    with :ok <- File.write(temporal, contenido),
         :ok <- File.chmod(temporal, 0o600),
         :ok <- File.rename(temporal, s.ruta) do
      {:ok, %{s | tabla: tabla}}
    else
      {:error, motivo} -> {:error, "no se pudo escribir el archivo de clientes: #{motivo}"}
    end
  rescue
    e in ArgumentError -> {:error, String.replace_prefix(e.message, "clientes: ", "")}
  end

  defp archivo(tabla), do: Enum.map(tabla, fn {sha, c} -> a_json(sha, c) end)

  defp a_json(sha, c) do
    %{
      "nombre" => c.nombre,
      "nivel" => Atom.to_string(c.nivel),
      "sha256" => sha,
      "por_minuto" => c.por_minuto,
      "fichas_dia" => c.fichas_dia,
      "floppy" => c.floppy
    }
    |> sin_nulos()
  end

  defp sin_nulos(mapa), do: Map.reject(mapa, fn {_, v} -> is_nil(v) end)

  defp validar!(lista) when is_list(lista) do
    clientes = Enum.map(lista, &cliente!/1)

    duplicado = fn campo ->
      clientes |> Enum.frequencies_by(& &1[campo]) |> Enum.find(&(elem(&1, 1) > 1))
    end

    for campo <- [:nombre, :sha256],
        d = duplicado.(campo),
        do:
          raise(
            ArgumentError,
            "clientes: #{campo} repetido (#{if campo == :nombre, do: elem(d, 0), else: "una llave"})"
          )

    Map.new(clientes, &{&1.sha256, Map.delete(&1, :sha256)})
  end

  defp validar!(_), do: raise(ArgumentError, "clientes: el archivo debe ser una lista JSON")

  defp cliente!(%{"nombre" => nombre, "nivel" => nivel, "sha256" => sha} = c)
       when is_binary(nombre) and nombre != "" do
    sobran = Map.keys(c) -- @campos
    niveles = Enum.map(Wicker.Turno.niveles(), &Atom.to_string/1)

    cond do
      not (nombre =~ @nombre) ->
        raise ArgumentError,
              "clientes: nombre #{inspect(nombre)} inválido (minúsculas, cifras, - y _, hasta 40)"

      sobran != [] ->
        raise ArgumentError, "clientes: #{nombre} trae campos desconocidos #{inspect(sobran)}"

      nivel not in niveles ->
        raise ArgumentError, "clientes: #{nombre} tiene nivel #{inspect(nivel)}"

      not (is_binary(sha) and sha =~ ~r/\A[0-9a-f]{64}\z/) ->
        raise ArgumentError, "clientes: #{nombre} sin sha256 válido"

      not (is_nil(c["floppy"]) or (is_binary(c["floppy"]) and c["floppy"] =~ @floppy)) ->
        raise ArgumentError, "clientes: #{nombre} tiene un floppy inválido"

      true ->
        %{
          nombre: nombre,
          nivel: String.to_existing_atom(nivel),
          sha256: sha,
          por_minuto: limite!(c, "por_minuto"),
          fichas_dia: limite!(c, "fichas_dia"),
          floppy: c["floppy"]
        }
    end
  end

  defp cliente!(_),
    do: raise(ArgumentError, "clientes: cada cliente lleva nombre, nivel y sha256")

  defp limite!(c, campo) do
    case c[campo] do
      nil -> nil
      n when is_integer(n) and n > 0 -> n
      _ -> raise ArgumentError, "clientes: #{c["nombre"]}.#{campo} debe ser un entero positivo"
    end
  end
end
