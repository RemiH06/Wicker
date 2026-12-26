defmodule Wicker.EntregaTest do
  use ExUnit.Case, async: true

  import Wicker.Prueba
  alias Wicker.{Access, Clientes, Entregas}

  @equipo "equipo.cloudflareaccess.com"
  @aud "aud-de-la-pagina"
  @api "https://api.ejemplo.test/v1"
  @secreto String.duplicate("s", 32)

  setup_all do
    {:ok, privada: :public_key.generate_key({:rsa, 2048, 65_537})}
  end

  # Un JWT como los de Access, firmado con `privada`. `cambios` pisa reclamaciones o la cabecera.
  defp jwt(privada, cambios \\ %{}, cabecera \\ %{}) do
    b64 = &Base.url_encode64(&1, padding: false)
    h = Map.merge(%{"alg" => "RS256", "kid" => "k1"}, cabecera)

    p =
      Map.merge(
        %{
          "iss" => "https://" <> @equipo,
          "aud" => [@aud],
          "email" => "Alguien@Ejemplo.test",
          "exp" => System.system_time(:second) + 600,
          "nbf" => System.system_time(:second) - 10
        },
        cambios
      )

    firmado = b64.(JSON.encode!(h)) <> "." <> b64.(JSON.encode!(p))
    firmado <> "." <> b64.(:public_key.sign(firmado, :sha256, privada))
  end

  defp publica(privada), do: {:RSAPublicKey, elem(privada, 2), elem(privada, 3)}

  defp access(ctx, obtener \\ nil) do
    obtener = obtener || fn -> {:ok, %{"k1" => publica(ctx.privada)}} end
    nombre = :"#{ctx.test} access #{System.unique_integer()}"
    start_supervised!({Access, name: nombre, obtener: obtener}, id: nombre)
    %{access: nombre, equipo: @equipo, aud: @aud}
  end

  defp entregas(cs, opts \\ []) do
    ruta = Keyword.get_lazy(opts, :ruta, fn -> temporal(".json") end)
    nombre = :"entregas #{Path.basename(ruta)} #{System.unique_integer()}"
    spec = {Entregas, [ruta: ruta, clientes: cs, name: nombre] ++ opts}
    start_supervised!(spec, id: nombre)
    nombre
  end

  defp orden(extra \\ %{}),
    do:
      Map.merge(
        %{"correo" => "alguien@ejemplo.test", "nombre" => "nuevo", "nivel" => "bajo"},
        extra
      )

  defp escuchar(plug) do
    spec = {Bandit, plug: plug, port: 0, ip: :loopback, startup_log: false}
    pid = start_supervised!(Supervisor.child_spec(spec, id: make_ref()))
    {:ok, {_, puerto}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{puerto}"
  end

  defp pedir(ctx, metodo, cabeceras) do
    {:ok, r} =
      Finch.build(metodo, ctx.pagina <> "/entrega", cabeceras, if(metodo == :post, do: ""))
      |> Finch.request(Wicker.Finch)

    r
  end

  defp con_sesion(ctx, extra \\ []),
    do: [{"cf-access-jwt-assertion", jwt(ctx.privada)} | extra]

  defp origen(ctx), do: {"origin", "https://" <> URI.parse(ctx.pagina).host}

  defp admin(ctx, metodo, ruta, cuerpo \\ nil) do
    cabeceras = [{"authorization", "Bearer " <> @secreto}, {"content-type", "application/json"}]

    {:ok, r} =
      Finch.build(metodo, ctx.admin <> ruta, cabeceras, cuerpo && JSON.encode!(cuerpo))
      |> Finch.request(Wicker.Finch)

    %{r | body: JSON.decode!(r.body)}
  end

  describe "Access.verificar/2" do
    test "acepta un JWT bueno y da el correo en minúsculas", ctx do
      assert Access.verificar(jwt(ctx.privada), access(ctx)) == {:ok, "alguien@ejemplo.test"}
    end

    test "rechaza otra app, otro emisor, vencido, sin correo y sin JWT", ctx do
      o = access(ctx)
      assert {:error, _} = Access.verificar(jwt(ctx.privada, %{"aud" => ["otra"]}), o)
      assert {:error, _} = Access.verificar(jwt(ctx.privada, %{"iss" => "https://otro"}), o)
      vencido = System.system_time(:second) - 120
      assert {:error, "vencido"} = Access.verificar(jwt(ctx.privada, %{"exp" => vencido}), o)
      assert {:error, "sin correo"} = Access.verificar(jwt(ctx.privada, %{"email" => nil}), o)
      assert {:error, "sin JWT"} = Access.verificar(nil, o)
      assert {:error, _} = Access.verificar("a.b", o)
    end

    test "rechaza firma ajena, contenido cambiado y alg none", ctx do
      o = access(ctx)
      otra = :public_key.generate_key({:rsa, 2048, 65_537})
      assert {:error, "firma inválida"} = Access.verificar(jwt(otra), o)

      [h, _, f] = String.split(jwt(ctx.privada), ".")
      p = Base.url_encode64(JSON.encode!(%{"email" => "otro@ejemplo.test"}), padding: false)
      assert {:error, "firma inválida"} = Access.verificar(Enum.join([h, p, f], "."), o)

      assert {:error, _} = Access.verificar(jwt(ctx.privada, %{}, %{"alg" => "none"}), o)
    end

    test "con un kid desconocido baja las llaves otra vez, a lo más una vez por minuto", ctx do
      yo = self()

      o =
        access(ctx, fn ->
          send(yo, :bajada)
          {:ok, %{"k2" => publica(ctx.privada)}}
        end)

      assert {:ok, _} = Access.verificar(jwt(ctx.privada, %{}, %{"kid" => "k2"}), o)
      assert_received :bajada
      assert {:error, _} = Access.verificar(jwt(ctx.privada, %{}, %{"kid" => "k9"}), o)
      refute_received :bajada
    end
  end

  describe "Entregas" do
    setup do
      cs =
        clientes_en_archivo([%{nombre: "remi", nivel: "alto", sha256: Clientes.hash("de-remi")}])

      {:ok, cs: cs}
    end

    test "entrega una vez: crea el cliente con su llave y borra la orden", %{cs: cs} do
      es = entregas(cs)
      extra = %{"por_minuto" => 5, "access_id" => "id.access", "access_secreto" => "secreto"}
      assert {:ok, %{con_access: true}} = Entregas.crear(es, orden(extra))

      assert {:ok, llave, o} = Entregas.entregar(es, "alguien@ejemplo.test")
      assert o["access_secreto"] == "secreto"
      assert %{nombre: "nuevo", nivel: :bajo, por_minuto: 5} = Clientes.buscar(cs, llave)

      assert Entregas.entregar(es, "alguien@ejemplo.test") == {:error, :no_hay}
      assert Entregas.listar(es) == []
    end

    test "valida contra los clientes y contra las otras órdenes", %{cs: cs} do
      es = entregas(cs)
      assert {:error, _} = Entregas.crear(es, orden(%{"nombre" => "remi"}))
      assert {:error, _} = Entregas.crear(es, orden(%{"nivel" => "dios"}))
      assert {:error, _} = Entregas.crear(es, orden(%{"correo" => "sin-arroba"}))
      assert {:error, _} = Entregas.crear(es, orden(%{"access_id" => "solo-id"}))

      assert {:error, _} =
               Entregas.crear(es, orden(%{"access_id" => "a", "access_secreto" => "con espacio"}))

      assert {:error, _} = Entregas.crear(es, orden(%{"sobra" => 1}))

      assert {:ok, _} = Entregas.crear(es, orden(%{"correo" => " Alguien@Ejemplo.TEST "}))
      assert {:error, _} = Entregas.crear(es, orden(%{"nombre" => "otro"}))
      assert {:error, _} = Entregas.crear(es, orden(%{"correo" => "otra@ejemplo.test"}))
    end

    test "RF-10: el floppy de la orden llega a la llave, aunque Wicker reinicie antes", ctx do
      ruta = temporal(".json")
      es = entregas(ctx.cs, ruta: ruta)
      assert {:ok, %{floppy: "docs"}} = Entregas.crear(es, orden(%{"floppy" => "docs"}))
      stop_supervised!(es)

      es = entregas(ctx.cs, ruta: ruta)
      assert [%{floppy: "docs"}] = Entregas.listar(es)
      assert {:ok, llave, _} = Entregas.entregar(es, "alguien@ejemplo.test")
      assert %{nombre: "nuevo", floppy: "docs"} = Clientes.buscar(ctx.cs, llave)
    end

    test "un floppy mal escrito no se vuelve una llave de chat normal", %{cs: cs} do
      es = entregas(cs)

      for malo <- ["", "../boveda", ["docs"], 1],
          do: assert({:error, _} = Entregas.crear(es, orden(%{"floppy" => malo})))

      assert Entregas.listar(es) == []
      # Sin floppy, o en null como lo manda un panel, sí es chat normal.
      assert {:ok, %{floppy: nil}} = Entregas.crear(es, orden(%{"floppy" => nil}))
    end

    test "caduca y se cancela", %{cs: cs} do
      reloj = :counters.new(1, [])
      es = entregas(cs, ahora: fn -> :counters.get(reloj, 1) end, caducidad_s: 100)
      {:ok, _} = Entregas.crear(es, orden())
      :counters.add(reloj, 1, 100)
      assert Entregas.pendiente(es, "alguien@ejemplo.test") == nil

      {:ok, _} = Entregas.crear(es, orden())
      assert Entregas.cancelar(es, "nuevo") == :ok
      assert Entregas.entregar(es, "alguien@ejemplo.test") == {:error, :no_hay}
    end

    test "sobrevive a un reinicio, con el archivo en 600", %{cs: cs} do
      ruta = temporal(".json")
      es = entregas(cs, ruta: ruta)
      {:ok, _} = Entregas.crear(es, orden())
      assert File.stat!(ruta).mode |> Bitwise.band(0o777) == 0o600
      stop_supervised!(es)

      es = entregas(cs, ruta: ruta)
      assert %{nombre: "nuevo"} = Entregas.pendiente(es, "alguien@ejemplo.test")
    end

    test "si el nombre se tomó después de la orden, no entrega y la orden sigue", %{cs: cs} do
      es = entregas(cs)
      {:ok, _} = Entregas.crear(es, orden())
      {:ok, _, _} = Clientes.crear(cs, %{"nombre" => "nuevo", "nivel" => "bajo"})
      assert {:error, _} = Entregas.entregar(es, "alguien@ejemplo.test")
      assert Entregas.pendiente(es, "alguien@ejemplo.test")
    end
  end

  describe "la página y la administración" do
    setup ctx do
      cs =
        clientes_en_archivo([%{nombre: "remi", nivel: "alto", sha256: Clientes.hash("de-remi")}])

      es = entregas(cs)
      niveles = %{bajo: %{modelos: ["principal", "polymath"], tope: 1024}}
      opts = Map.merge(access(ctx), %{entregas: es, api: @api, niveles: niveles})
      pagina = escuchar({Wicker.Entrega, Map.to_list(opts)})

      admin =
        escuchar(
          {Wicker.Admin,
           llave: @secreto,
           clientes: cs,
           entregas: es,
           llama_swap: "http://127.0.0.1:1",
           registro: temporal(".jsonl")}
        )

      {:ok, pagina: pagina, admin: admin, cs: cs, es: es}
    end

    test "sin JWT válido, 403; con encabezado de correo inventado, también", ctx do
      assert pedir(ctx, :get, []).status == 403

      assert pedir(ctx, :get, [{"cf-access-authenticated-user-email", "alguien@ejemplo.test"}]).status ==
               403

      assert pedir(ctx, :get, [{"cf-access-jwt-assertion", "x.y.z"}]).status == 403
    end

    test "de punta a punta: orden en el panel, una sola vista con Qwen Code", ctx do
      r =
        admin(ctx, :post, "/entregas", %{
          correo: "alguien@ejemplo.test",
          nombre: "nuevo",
          nivel: "bajo",
          access_id: "id.access",
          access_secreto: "secreto-de-access"
        })

      assert r.status == 201
      refute Map.has_key?(r.body["entrega"], "access_secreto")

      assert [%{"nombre" => "nuevo", "con_access" => true}] =
               admin(ctx, :get, "/entregas").body["entregas"]

      # GET no consume.
      for _ <- 1..2, do: assert(pedir(ctx, :get, con_sesion(ctx)).body =~ "Ver mi acceso")

      # POST sin Origin del mismo sitio, tampoco.
      assert pedir(ctx, :post, con_sesion(ctx)).status == 403
      assert pedir(ctx, :post, con_sesion(ctx, [{"origin", "https://malo.test"}])).status == 403

      r = pedir(ctx, :post, con_sesion(ctx, [origen(ctx)]))
      assert r.status == 200
      assert {"cache-control", "no-store"} in r.headers
      assert [csp] = for({"content-security-policy", v} <- r.headers, do: v)
      assert csp =~ "default-src 'none'"
      [_, llave] = Regex.run(~r/id="llave" readonly value="([0-9a-f]{64})"/, r.body)
      assert %{nombre: "nuevo", nivel: :bajo} = Clientes.buscar(ctx.cs, llave)
      assert r.body =~ "WICKER_API_KEY=#{llave}"
      assert r.body =~ "secreto-de-access"
      assert r.body =~ @api

      # Segunda vez: ya no.
      r = pedir(ctx, :post, con_sesion(ctx, [origen(ctx)]))
      assert r.body =~ "Sin entrega pendiente"
      refute r.body =~ llave
      assert admin(ctx, :get, "/entregas").body["entregas"] == []
    end

    test "sin token de Access, solo base y llave", ctx do
      {:ok, _} = Entregas.crear(ctx.es, orden())
      r = pedir(ctx, :post, con_sesion(ctx, [origen(ctx)]))
      assert r.body =~ ~r/id="llave" readonly value="[0-9a-f]{64}"/
      refute r.body =~ "settings.json"
      refute r.body =~ "colección"
    end

    test "RF-10: con floppy dice qué contesta y no arma Qwen Code", ctx do
      r =
        admin(ctx, :post, "/entregas", %{
          correo: "alguien@ejemplo.test",
          nombre: "nuevo",
          nivel: "bajo",
          floppy: "docs",
          access_id: "id.access",
          access_secreto: "secreto-de-access"
        })

      assert r.status == 201 and r.body["entrega"]["floppy"] == "docs"
      assert [%{"floppy" => "docs"}] = admin(ctx, :get, "/entregas").body["entregas"]

      r = pedir(ctx, :post, con_sesion(ctx, [origen(ctx)]))
      [_, llave] = Regex.run(~r/id="llave" readonly value="([0-9a-f]{64})"/, r.body)
      assert %{nivel: :bajo, floppy: "docs"} = Clientes.buscar(ctx.cs, llave)

      assert r.body =~ "<code>docs</code>" and r.body =~ "No encontrado"
      # Una llave con floppy solo ve `principal`, aunque el nivel tenga más.
      assert r.body =~ "<code>principal</code>" and not (r.body =~ "polymath")
      refute r.body =~ "Qwen" or r.body =~ "settings.json"

      # Sin estos dos encabezados la API no contesta desde fuera.
      assert r.body =~ ~s(id="access-id" readonly value="id.access")
      assert r.body =~ ~s(id="access-secreto" readonly value="secreto-de-access")
    end

    test "con floppy y sin token de Access no menciona encabezados", ctx do
      {:ok, _} = Entregas.crear(ctx.es, orden(%{"floppy" => "docs"}))
      r = pedir(ctx, :post, con_sesion(ctx, [origen(ctx)]))
      assert r.body =~ "<code>docs</code>"
      refute r.body =~ "CF-Access"
    end

    test "un correo ajeno no ve la orden de otro", ctx do
      {:ok, _} = Entregas.crear(ctx.es, orden(%{"correo" => "otra@ejemplo.test"}))
      assert pedir(ctx, :post, con_sesion(ctx, [origen(ctx)])).body =~ "Sin entrega pendiente"
      assert Entregas.pendiente(ctx.es, "otra@ejemplo.test")
    end

    test "el panel cancela y valida", ctx do
      assert admin(ctx, :post, "/entregas", %{correo: "x@y.test", nombre: "remi", nivel: "bajo"}).status ==
               422

      assert admin(ctx, :post, "/entregas", %{correo: "x@y.test", nombre: "otro", nivel: "bajo"}).status ==
               201

      assert admin(ctx, :delete, "/entregas/otro").status == 200
      assert admin(ctx, :delete, "/entregas/otro").status == 404
    end
  end

  test "settings.json de Qwen Code con los modelos y el tope del nivel" do
    o = %{api: @api, niveles: %{bajo: %{modelos: ["principal", "polymath"], tope: 1024}}}

    s =
      Wicker.Entrega.qwen_settings(
        %{"nivel" => :bajo, "access_id" => "i", "access_secreto" => "s"},
        ["principal", "polymath"],
        o
      )

    assert s["model"] == %{"name" => "principal", "baseUrl" => @api}
    assert [p, _] = s["modelProviders"]["openai"]
    assert p["generationConfig"]["samplingParams"]["max_tokens"] == 1024

    assert p["generationConfig"]["customHeaders"] == %{
             "CF-Access-Client-Id" => "i",
             "CF-Access-Client-Secret" => "s"
           }
  end
end
