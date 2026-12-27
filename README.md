![Elixir](https://img.shields.io/badge/-Elixir-4B275F?style=for-the-badge&logo=elixir&logoColor=white)
![Docker](https://img.shields.io/badge/-Docker-2496ED?style=for-the-badge&logo=docker&logoColor=white)

```ascii
██╗    ██╗██╗ ██████╗██╗  ██╗███████╗██████╗
██║    ██║██║██╔════╝██║ ██╔╝██╔════╝██╔══██╗
██║ █╗ ██║██║██║     █████╔╝ █████╗  ██████╔╝
██║███╗██║██║██║     ██╔═██╗ ██╔══╝  ██╔══██╗
╚███╔███╔╝██║╚██████╗██║  ██╗███████╗██║  ██║
 ╚══╝╚══╝ ╚═╝ ╚═════╝╚═╝  ╚═╝╚══════╝╚═╝  ╚═╝

       by RemLam (@RemiH06)          version 0.1.0
```

![AGPL-3.0](https://img.shields.io/badge/License-AGPL--3.0-blue.svg?style=for-the-badge)

### Descripción general

**Wicker** es una API compatible con OpenAI que se pone delante de [llama-swap](https://github.com/mostlygeek/llama-swap) para repartir una sola GPU entre varios clientes: cada uno con su llave, su nivel de prioridad y sus cuotas, y un registro de uso que nunca guarda el contenido de los mensajes. Sirve para ofrecer modelos libres bajo demanda a usuarios comunes, por una interfaz de chat o por API, sin que su tráfico estorbe al del dueño de la máquina. El nombre viene de las canastas de mimbre que llevan el pan del horno: es la pieza que reparte lo que sale de [Bakery](https://github.com/RemiH06/Bakery).

Supone un servidor que atiende una respuesta a la vez (llama-server con `-np 1`). Por eso Wicker no reparte velocidad, reparte turnos: quién entra cuando se libera la GPU, cuánto puede ocupar y cuánto puede esperar.

```diff
- El puerto de administración (8066) nunca se publica: ni al tailnet, ni por un túnel, ni fuera de loopback.
- Cancelar del lado del cliente no libera al servidor: Wicker suelta el turno cuando llama-swap termina, no cuando el cliente se va.
```

## Instalación

1. Clonar el repositorio. Elixir no hace falta en la máquina: todo corre en Docker.

```bash
git clone https://github.com/RemiH06/Wicker.git
cd Wicker
```

2. Correr las pruebas (levantan un llama-swap falso; no hace falta GPU).

```bash
docker compose run --rm dev mix test
```

3. Crear el archivo de clientes fuera del repo. Guarda el SHA-256 de cada llave, nunca la llave. Una llave nueva a mano:

```bash
mkdir -m 700 ~/.config/wicker-clientes
k=$(openssl rand -hex 32); printf %s "$k" | sha256sum   # guarda $k para el cliente; el hash va al archivo
```

```json
[{"nombre": "yo", "nivel": "alto", "sha256": "<64 hex>"},
 {"nombre": "webui", "nivel": "bajo", "sha256": "<64 hex>", "por_minuto": 20, "fichas_dia": 200000}]
```

Con `"floppy": "<nombre>"`, la llave de ese cliente queda atada a esa colección de documentos (ver [Funcionalidades](#funcionalidades)).

4. Poner la configuración en `~/.config/wicker.env` (ver [Argumentos de ejecución](#argumentos-de-ejecución)) y levantar la versión de producción. Publica 8063, 8064, 8066 y 8067 solo en `127.0.0.1`.

```bash
docker compose -f compose.prod.yaml up -d --build
```

5. Opcional: el Open WebUI para clientes de nivel bajo, que solo habla con la entrada baja.

```bash
docker compose -f externos/compose.yaml up -d
```

## Argumentos de ejecución

Wicker se configura con variables de entorno.

- `WICKER_LLAMA_SWAP` URL de llama-swap (por defecto `http://127.0.0.1:8090`).
- `WICKER_LLAMA_SWAP_LLAVE` llave de llama-swap. Va junto con `WICKER_CLIENTES`: con una y sin la otra, Wicker no arranca.
- `WICKER_CLIENTES` ruta del archivo de clientes. Sin él, el nivel lo da solo el puerto de entrada.
- `WICKER_ADMIN_LLAVE` secreto del puerto de administración, de 32 caracteres o más. Sin él, ese puerto no se abre.
- `WICKER_ENTREGA_EQUIPO`, `WICKER_ENTREGA_AUD` y `WICKER_ENTREGA_API` abren la página de entrega (8067): el dominio del equipo de Cloudflare Access, el AUD de la app de Access que la protege y la base de la API que se le da al cliente. Van las tres o ninguna, y piden `WICKER_CLIENTES`.
- `WICKER_TELEGRAM_TOKEN` token del bot de Telegram. Sin él, el adaptador no arranca. Con él pide `WICKER_TELEGRAM_LLAVE` (llave de un cliente de `WICKER_CLIENTES`, de preferencia bajo y solo para el bot) y `WICKER_TELEGRAM_PERMITIDOS` (IDs de usuario de Telegram separados por comas).
- `WICKER_TELEGRAM_MODELO` modelo que usa el bot (por defecto `principal`) y `WICKER_TELEGRAM_API` la API de Wicker a la que llama (por defecto la entrada baja del mismo contenedor, `http://127.0.0.1:8064/v1`).
- `WICKER_DOLL` URL del servicio de [Doll](https://github.com/RemiH06/Doll) (`doll servir`) para los clientes con floppy. Sin ella, esos clientes reciben 503. Ese servicio no pide llave: va en loopback o en una red interna, nunca publicado.
- `WICKER_REGISTRO` ruta del registro de uso (por defecto `log/uso.jsonl`).
- `WICKER_GRACIA_MS` cuánto se guarda el turno para un nivel alto que acaba de terminar (por defecto 300; 0 la apaga).
- `WICKER_PACIENCIA_S` cuánto espera un bajo antes de que un nivel medio sin pausas le ceda un turno (por defecto 20). Sumado a lo que dura un turno medio, debe caber en `WICKER_ESPERA_BAJO_S`.
- `WICKER_TOPE_BAJO` tope de fichas de salida por respuesta del nivel bajo (por defecto 1024).
- `WICKER_MODELOS_BAJO` modelos que puede pedir el nivel bajo, separados por comas (por defecto `principal,polymath`).
- `WICKER_RELEVO_BAJO` modelos que atienden al nivel bajo si ya están cargados en lugar del que pidió, como `marcha:modelo=relevo` separados por comas (por defecto `alta:principal=qwen,alta:principal=vision`; vacío los apaga).
- `WICKER_ESPERA_BAJO_S` lo más que espera un bajo en la fila antes de un 503 (por defecto 120). Detrás de Cloudflare, menos de 90: ver el latido en Funcionalidades.

## Funcionalidades

- `POST /v1/chat/completions` (con y sin streaming) y `GET /v1/models`, reenviados tal cual a llama-swap. Wicker suma alrededor de 1 ms a la primera ficha.
- Latido detrás de Cloudflare, que corta con 524 si pasan 125 s sin recibir nada: tras 90 s de silencio (fila, carga del modelo, una respuesta larga), Wicker manda un comentario SSE (`: esperando`) o, sin streaming, una línea vacía antes del JSON. Los clientes ignoran los dos. El primer latido ya salió con 200, así que una falla posterior llega en el cuerpo, como `{"error": {"message": ..., "type": "wicker", "code": 503}}`. Solo pasa con lo que trae `cf-ray`; un cliente directo recibe los códigos de siempre.
- Un turno a la vez con prioridad por nivel (`alto`, `medio`, `bajo`): al liberarse la GPU entra el nivel más alto y, dentro del nivel, el más viejo. Lo que ya corre no se interrumpe.
- Ventana de gracia: tras un turno alto, el turno se guarda unos milisegundos para que una conversación de varios pasos no pierda su lugar frente a un bajo.
- Paciencia: un trabajo por lotes en nivel medio no deja fuera a los bajos. Si al soltarse un turno medio el bajo más viejo ya esperó 20 s, entra él antes que el siguiente medio; a lo más uno por cada turno medio. El nivel alto no cede.
- Llaves por cliente con hash. El nivel de una petición es el menor entre el de su llave y el de su puerto de entrada: el puerto es un techo, así que una llave alta filtrada no sirve como alta por la entrada pública.
- Cuotas por cliente: peticiones por minuto y fichas de salida por día (día de Guadalajara), con 429 y `Retry-After`. Las fichas del día se reconstruyen del registro al reiniciar.
- Reglas del nivel bajo: lista blanca de modelos, tope de fichas, espera acotada en la fila, y nunca saca un modelo cargado de la GPU (lee la marcha y lo cargado en llama-swap antes de formarse y otra vez al tomar el turno). Un modelo que corre solo en CPU (`--device none` en su comando) no cuenta como cargado. Si lo cargado es el relevo de lo que pidió, lo atiende ese modelo en vez de recibir 503, y el registro lo anota.
- Clientes con floppy: una llave atada a una colección de [Doll](https://github.com/RemiH06/Doll). La respuesta son solo citas textuales de esa colección, comprobadas y con su ubicación, o «No encontrado»: lo que redacta el modelo no sale, y si Doll falla no hay chat normal de respaldo. De cada petición se toma solo el último mensaje del usuario; modelo, `system` y herramientas del cliente se ignoran. Doll busca, arma el prompt y verifica las citas; Wicker pone el turno, el nivel y las cuotas. Si Doll falla o no conoce el floppy, 503. Con `stream: true` el texto llega en un solo evento, ya verificado. Una cita comprobada prueba que el texto existe en la colección, no que conteste bien la pregunta.
- Registro de uso en JSON por línea, solo con etiquetas y números: cliente, nivel, modelo, tiempos, fichas y motivo de rechazo. El contenido de los mensajes nunca se escribe.
- Administración en un puerto aparte, solo loopback y con su propio secreto: estado del turno y la fila, marcha de llama-swap, uso por cliente (hoy y 7 días), y alta, cambio (nivel, cuotas y floppy) y baja de clientes sin reiniciar. La llave de un cliente nuevo se entrega una sola vez. El panel de Bakery la usa para su hoja "Wicker".
- Entrega única tras iniciar sesión: la administración aparta un cliente para un correo y nadie ve su llave. Esa persona entra a `/entrega` detrás de Cloudflare Access; Wicker verifica la firma del JWT de Access, crea el cliente en ese momento y le muestra una sola vez la base de la API y la llave (y, si la orden trae token de servicio de Access, los archivos de Qwen Code listos). La orden puede llevar floppy: la página explica entonces que esa llave solo contesta con citas y, en vez de Qwen Code, da los dos encabezados de Access. La orden se borra al entregarse o a las 72 h. La llave nunca queda guardada en claro.
- Adaptador de Telegram: un cliente más, con su propia llave, cuota y nivel. Le pregunta a Telegram por mensajes nuevos (long polling), así que no abre puertos. Solo contesta en chats privados de una lista de IDs; a los demás no les responde. Cada chat es una conversación cuyo historial vive solo en memoria, con tope, y se borra con `/nuevo`, tras 6 horas sin mensajes o al reiniciar. Si el adaptador cae, el supervisor lo levanta.
- Contenedor de solo lectura, sin capacidades, sin distribución de Erlang y con tope de 200 MB de memoria.

## Funcionalidades futuras

- Adaptador de Matrix.

## Autoría

por RemLam ([@RemiH06](https://github.com/RemiH06))
