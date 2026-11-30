import Config

# Una entrada por puerto: el nivel lo da el puerto por el que entra la petición
# (RF-00). El 8063 se publica al tailnet; el 8064 solo existe en la red de Docker.
# Las pruebas levantan sus propias entradas en puertos libres. (Va en un `if` y no
# en un segundo `config`: Config mezcla las listas de palabras clave, no las reemplaza.)
config :wicker, entradas: if(config_env() == :test, do: [], else: [alto: 8063, bajo: 8064])
