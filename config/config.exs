import Config

# Una entrada por puerto: el nivel lo da el puerto por el que entra la petición
# (RF-00). El 8063 se publica al tailnet; el 8064 solo existe en la red de Docker.
# Las pruebas levantan sus propias entradas en puertos libres. (Va en un `if` y no
# en un segundo `config`: Config mezcla las listas de palabras clave, no las reemplaza.)
config :wicker, entradas: if(config_env() == :test, do: [], else: [alto: 8063, bajo: 8064])

# Administración (Wicker.Admin) para el panel de Bakery: solo loopback del host, nunca publicada.
# Se abre solo si además está WICKER_ADMIN_LLAVE.
config :wicker, admin_puerto: if(config_env() == :test, do: nil, else: 8066)

# Página de entrega única (Wicker.Entrega): loopback del host, publicada por el túnel solo en
# `/entrega` y detrás de Access. Se abre solo con las tres WICKER_ENTREGA_* de runtime.exs.
config :wicker, entrega_puerto: if(config_env() == :test, do: nil, else: 8067)
