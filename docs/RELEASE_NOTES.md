# Lumen iOS 6.0.0 (build 61) - reescritura nativa desde cero

Esta build NO es una evolucion de la app anterior de WKWebView: es una app nueva.

## Que cambia de raiz

- **Reproductor nativo**: AVPlayer. El video ya no corre dentro de un WKWebView, asi que
  desaparecen el bridge JavaScript, el PiP rechazado por script y los limites del embed.
- **PiP real**: AVPictureInPictureController sobre el AVPlayerLayer, con PiP automatico al
  salir de la app (`canStartPictureInPictureAutomaticallyFromInline`) y boton PiP en el reproductor.
- **Audio en segundo plano real**: AVAudioSession `.playback` + `UIBackgroundModes: audio`,
  controles en pantalla bloqueada (play/pausa, siguiente, anterior, +-10 s, barra).
- **Sin anuncios por construccion**: no se carga la pagina de YouTube; se extraen los streams
  del endpoint `player` de InnerTube. No hay inventario publicitario que bloquear.
- **1080p H.264 real** en el camino HLS (el embed web ignoraba la calidad).
- **Shorts** con la misma tuberia nativa, sin doble audio ni cortes.
- **Suscripciones e historial locales** (JSON en el sandbox + RSS publico de cada canal).
  No dependen del login de Google, que sigue bloqueado en clientes no oficiales.
- **Cola + autoplay**: primero la cola manual; si esta vacia, el siguiente video relacionado.
- **Diagnostico real** en Ajustes: peticiones, fallos, extracciones, ruta elegida (HLS o
  composicion), reintentos, atascos, latencia y log exportable.

## Como se sirve el video (honesto)

1. `youtubei/v1/player` con el cliente IOS; si falla, el cliente ANDROID (directos).
2. Si hay manifiesto HLS, se descarga, se reescribe para dejar SOLO variantes H.264 (YouTube
   mezcla VP9/AV1 que AVFoundation no decodifica) y se sirve a AVPlayer desde un mini servidor
   loopback en 127.0.0.1. Los segmentos los baja AVPlayer directamente de googlevideo.
3. Si no hay HLS: composicion `AVMutableComposition` con video H.264 progresivo + audio AAC.
4. Si tampoco: MP4 muxed clasico.

Los enlaces de googlevideo caducan (~6 h) y van firmados por IP: la app re-extrae sola cuando
AVPlayer falla, manteniendo la posicion.

## Limites reales (no se promete lo que no hay)

- Si YouTube cambia los clientes de extraccion o exige atestacion, la extraccion puede dejar
  de funcionar hasta que se actualice Lumen. No hay milagro: es un cliente no oficial.
- Directos: funcionan cuando YouTube entrega manifiesto HLS (cliente ANDROID). Si no lo
  entrega, la app lo dice y no inventa un reproductor.
- No hay login de cuenta, ni YouTube Premium, ni descargas, ni comentarios, ni likes.
- 4K queda fuera del camino HLS en iOS porque las variantes 4K llegan en VP9/AV1; AVFoundation
  no las decodifica de forma fiable. El techo practico es 1080p H.264.

## Verificado en CI (no en tu iPhone)

- Compilacion arm64 Release con `SWIFT_TREAT_WARNINGS_AS_ERRORS=YES` y cero warnings.
- Tests host-side sobre la misma logica pura que compila la app: parseo de `player`, resolucion
  de streams, reescritura HLS, parser de feeds, RSS, store y servidor loopback.
- Verificacion del Info.plist compilado y del contenido real de la IPA.
- Sonda en vivo (no bloqueante): extraccion real + reproduccion real con AVPlayer en el runner.

Nada de esto sustituye a probarlo en tu iPhone con Sideloadly.
