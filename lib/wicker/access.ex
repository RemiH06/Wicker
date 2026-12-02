defmodule Wicker.Access do
  @moduledoc """
  Verifica el JWT que Cloudflare Access pone en `Cf-Access-Jwt-Assertion` y saca el correo de
  quien inició sesión (iteración 4d). Nunca se confía en `Cf-Access-Authenticated-User-Email`:
  cualquiera que alcance el puerto (el loopback de Pixilate, la red `wicker`) puede inventarlo;
  la firma no.

  Revisa firma RS256 con las llaves públicas del equipo (`https://<equipo>/cdn-cgi/access/certs`),
  `iss`, `aud` (la app de Access de la página), `exp` y `nbf`.

  Es un proceso porque guarda las llaves: las pide al arrancar la primera verificación y otra vez
  solo si llega un `kid` que no conoce (Cloudflare las rota), a lo más una vez por minuto para que
  un JWT inventado no sirva para martillar a Cloudflare.
  """
  use GenServer
  require Logger

  @holgura_s 60
  @reintento_ms 60_000

  def start_link(opts) do
    {nombre, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: nombre)
  end

  @doc """
  `{:ok, correo}` en minúsculas o `{:error, motivo}`. `o` trae `equipo` (el dominio
  `<algo>.cloudflareaccess.com`), `aud` y `access` (este proceso).
  """
  def verificar(jwt, o) when is_binary(jwt) do
    with [h64, p64, f64] <- String.split(jwt, "."),
         {:ok, cabecera} <- decodificar(h64),
         %{"alg" => "RS256", "kid" => kid} when is_binary(kid) <- cabecera,
         {:ok, firma} <- Base.url_decode64(f64, padding: false),
         {:ok, llave} <- GenServer.call(o.access, {:llave, kid}, 10_000),
         true <- :public_key.verify(h64 <> "." <> p64, :sha256, firma, llave) || :firma,
         {:ok, datos} <- decodificar(p64) do
      revisar(datos, o)
    else
      :firma -> {:error, "firma inválida"}
      {:error, motivo} -> {:error, motivo}
      _ -> {:error, "JWT mal formado o con otro algoritmo"}
    end
  end

  def verificar(_, _), do: {:error, "sin JWT"}

  defp revisar(d, o) do
    ahora = System.system_time(:second)
    aud = List.wrap(d["aud"])

    cond do
      d["iss"] != "https://" <> o.equipo ->
        {:error, "emisor ajeno"}

      o.aud not in aud ->
        {:error, "es de otra app de Access"}

      not (is_integer(d["exp"]) and d["exp"] + @holgura_s > ahora) ->
        {:error, "vencido"}

      is_integer(d["nbf"]) and d["nbf"] - @holgura_s > ahora ->
        {:error, "todavía no vale"}

      not (is_binary(d["email"]) and d["email"] =~ ~r/\A[^@\s]+@[^@\s]+\z/) ->
        {:error, "sin correo"}

      true ->
        {:ok, String.downcase(d["email"])}
    end
  end

  defp decodificar(parte) do
    with {:ok, crudo} <- Base.url_decode64(parte, padding: false),
         {:ok, %{} = mapa} <- JSON.decode(crudo) do
      {:ok, mapa}
    else
      _ -> {:error, "JWT mal formado"}
    end
  end

  @doc "Las llaves de `https://<equipo>/cdn-cgi/access/certs`, como mapa de `kid` a llave RSA."
  def descargar(equipo, finch \\ Wicker.Finch) do
    peticion = Finch.build(:get, "https://#{equipo}/cdn-cgi/access/certs")

    with {:ok, %{status: 200, body: cuerpo}} <-
           Finch.request(peticion, finch, receive_timeout: 5_000),
         {:ok, %{"keys" => llaves}} when is_list(llaves) <- JSON.decode(cuerpo) do
      {:ok, Map.new(for(%{"kty" => "RSA", "kid" => k} = j <- llaves, do: {k, rsa(j)}))}
    else
      otro -> {:error, "no se pudieron bajar las llaves de Access: #{inspect(otro, limit: 3)}"}
    end
  end

  defp rsa(%{"n" => n, "e" => e}) do
    entero = &(&1 |> Base.url_decode64!(padding: false) |> :binary.decode_unsigned())
    {:RSAPublicKey, entero.(n), entero.(e)}
  end

  @impl true
  def init(opts) do
    # `obtener` se cambia en las pruebas; en producción baja las llaves del equipo.
    obtener = Keyword.get_lazy(opts, :obtener, fn -> fn -> descargar(opts[:equipo]) end end)
    {:ok, %{obtener: obtener, llaves: %{}, ultima: nil}}
  end

  @impl true
  def handle_call({:llave, kid}, _from, s) do
    case s.llaves do
      %{^kid => llave} ->
        {:reply, {:ok, llave}, s}

      _ ->
        s = if reciente?(s.ultima), do: s, else: refrescar(s)

        respuesta =
          if l = s.llaves[kid], do: {:ok, l}, else: {:error, "llave de Access desconocida"}

        {:reply, respuesta, s}
    end
  end

  defp reciente?(nil), do: false
  defp reciente?(t), do: System.monotonic_time(:millisecond) - t < @reintento_ms

  defp refrescar(s) do
    s = %{s | ultima: System.monotonic_time(:millisecond)}

    case s.obtener.() do
      {:ok, llaves} ->
        %{s | llaves: llaves}

      {:error, motivo} ->
        Logger.warning(motivo)
        s
    end
  end
end
