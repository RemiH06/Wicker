defmodule Wicker.AdminTest do
  use ExUnit.Case, async: true

  import Wicker.Prueba
  alias Wicker.Clientes

  @secreto String.duplicate("s", 32)

  defp escuchar(plug) do
    spec = {Bandit, plug: plug, port: 0, ip: :loopback, startup_log: false}
    pid = start_supervised!(Supervisor.child_spec(spec, id: make_ref()))
    {:ok, {_, puerto}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{puerto}"
  end

  setup context do
    turno = start_supervised!({Wicker.Turno, name: context.test})
    cuota = start_supervised!({Wicker.Cuota, name: :"#{context.test} cuota"})
    cs = clientes_en_archivo([%{nombre: "remi", nivel: "alto", sha256: Clientes.hash("de-remi")}])
    registro = temporal(".jsonl")
    llama = escuchar({Wicker.LlamaFalso, avisar: self()})
    comun = [llama_swap: llama, registro: registro, turno: turno, clientes: cs]

    api =
      escuchar(
        {Wicker.Router,
         comun ++
           [
             nivel: :alto,
             cuota: cuota,
             llave: "de-wicker",
             niveles: %{bajo: %{modelos: ["principal"]}}
           ]}
      )

    admin = escuchar({Wicker.Admin, comun ++ [llave: @secreto, llave_llama: "de-wicker"]})
    {:ok, api: api, admin: admin, turno: turno, registro: registro}
  end

  defp admin(ctx, metodo, ruta, cuerpo \\ nil, secreto \\ @secreto) do
    cabeceras = [{"authorization", "Bearer " <> secreto}, {"content-type", "application/json"}]
    cuerpo = cuerpo && JSON.encode!(cuerpo)

    {:ok, r} =
      Finch.build(metodo, ctx.admin <> ruta, cabeceras, cuerpo) |> Finch.request(Wicker.Finch)

    %{r | body: JSON.decode!(r.body)}
  end

  defp modelos(ctx, llave) do
    {:ok, r} =
      Finch.build(:get, ctx.api <> "/v1/models", [{"authorization", "Bearer " <> llave}])
      |> Finch.request(Wicker.Finch)

    if r.status == 200, do: JSON.decode!(r.body)["data"] |> Enum.map(& &1["id"]), else: r.status
  end

  test "sin el secreto, 401; y no arranca con un secreto corto", ctx do
    assert admin(ctx, :get, "/estado", nil, "").status == 401
    assert admin(ctx, :get, "/estado", nil, String.duplicate("x", 32)).status == 401
    # Una llave de cliente no abre la administración.
    assert admin(ctx, :get, "/uso", nil, "de-remi").status == 401

    assert_raise ArgumentError, ~r/32/, fn ->
      Wicker.Admin.init(llave: "corta", llama_swap: "x", registro: "x")
    end
  end

  test "un cliente creado entra al momento, el cambio aplica y al revocarlo ya no", ctx do
    r = admin(ctx, :post, "/clientes", %{nombre: "nuevo", nivel: "alto", por_minuto: 5})
    assert r.status == 201

    assert r.body["cliente"] == %{
             "nombre" => "nuevo",
             "nivel" => "alto",
             "por_minuto" => 5,
             "fichas_dia" => nil,
             "floppy" => nil
           }

    llave = r.body["llave"]
    assert get_in(r.headers |> Map.new(), ["cache-control"]) == "no-store"

    assert modelos(ctx, llave) == ["principal", "qwen"]

    # Bajarlo de nivel le aplica las restricciones de lo bajo en la siguiente petición.
    assert admin(ctx, :patch, "/clientes/nuevo", %{nivel: "bajo"}).status == 200
    assert modelos(ctx, llave) == ["principal"]

    assert admin(ctx, :patch, "/clientes/nuevo", %{nivel: "jefe"}).status == 422
    assert admin(ctx, :patch, "/clientes/nadie", %{nivel: "bajo"}).status == 404
    assert admin(ctx, :post, "/clientes", %{nombre: "nuevo", nivel: "alto"}).status == 422

    assert admin(ctx, :delete, "/clientes/nuevo").status == 200
    assert modelos(ctx, llave) == 401
    assert modelos(ctx, "de-remi") == ["principal", "qwen"]
  end

  test "RF-10: el floppy se pone, se cambia y se quita sin reiniciar", ctx do
    r = admin(ctx, :post, "/clientes", %{nombre: "docs", nivel: "alto", floppy: "docs-iro"})
    assert r.status == 201 and r.body["cliente"]["floppy"] == "docs-iro"
    llave = r.body["llave"]
    # Atado a un floppy solo ve `principal`, aunque su nivel sea alto.
    assert modelos(ctx, llave) == ["principal"]

    assert admin(ctx, :patch, "/clientes/docs", %{floppy: "../boveda"}).status == 422

    assert admin(ctx, :patch, "/clientes/docs", %{floppy: "otro"}).body["cliente"]["floppy"] ==
             "otro"

    listados = admin(ctx, :get, "/uso").body["clientes"]
    assert %{"floppy" => "otro"} = Enum.find(listados, &(&1["nombre"] == "docs"))

    assert admin(ctx, :patch, "/clientes/docs", %{floppy: nil}).status == 200
    assert modelos(ctx, llave) == ["principal", "qwen"]
  end

  test "estado: turno y marcha; uso: clientes y lo que gastaron", ctx do
    :ok = Wicker.Turno.pedir(ctx.turno, :alto, :infinity, "remi")

    File.write!(
      ctx.registro,
      JSON.encode!(%{
        cliente: "remi",
        ts: DateTime.to_iso8601(DateTime.utc_now()),
        fichas_salida: 4
      })
    )

    e = admin(ctx, :get, "/estado").body
    assert e["turno"]["actual"] == %{"nivel" => "alto", "quien" => "remi"}
    assert e["horno"] == %{"marcha" => "alta", "cargados" => ["bonsai"]}

    u = admin(ctx, :get, "/uso").body
    assert [%{"nombre" => "remi", "nivel" => "alto"}] = u["clientes"]
    assert u["uso"]["remi"]["hoy"]["fichas_salida"] == 4
  end
end
