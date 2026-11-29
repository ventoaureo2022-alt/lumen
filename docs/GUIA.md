# LUMEN - guia de instalacion y uso (build 61)

Lumen es un cliente de YouTube para iPhone que reproduce con el reproductor nativo de iOS
(AVPlayer). No hay anuncios, hay PiP nativo real, audio en segundo plano y controles en la
pantalla bloqueada.

## Instalar en tu iPhone desde Windows

1. Descarga `Lumen.ipa` desde la release `v6.0-ios` del repositorio:
   https://github.com/ventoaureo2022-alt/lumen/releases
2. Abre Sideloadly, conecta el iPhone por cable y arrastra `Lumen.ipa`.
3. Escribe tu Apple ID y firma (firma gratuita: caduca a los 7 dias; vuelve a firmar cuando
   caduque, no se pierden los datos porque no hay cuenta vinculada).
4. En el iPhone: Ajustes > General > VPN y gestion de dispositivos > confia en el perfil.
5. Para que el PiP aparezca solo al salir de la app:
   Ajustes > General > Picture in Picture > activa "Iniciar PiP automaticamente".

## Que hace cada pestana

- **Inicio**: "Seguir viendo" (historial local con progreso), novedades de tus canales
  (RSS publico), y "Porque viste ..." (relacionados del ultimo video).
- **Shorts**: pager vertical con los Shorts de tus canales; al tocar uno se abre en el
  reproductor nativo (sin anuncios, con PiP y velocidad).
- **Suscripciones**: canales guardados en el iPhone. Anade canales pegando `@handle`,
  una URL de canal o un id `UC...`.
- **Biblioteca**: historial, guardados para luego y cola.
- **Ajustes**: calidad maxima, velocidad, autoplay, audio en segundo plano, PiP automatico,
  historial, borrado de datos y diagnostico.

## Controles del reproductor

| Gesto o boton | Que hace |
| --- | --- |
| Doble toque izquierda / derecha | -10 s / +10 s (configurable) |
| Mantener pulsado | 2x mientras mantienes |
| Deslizar vertical izquierda | Brillo de pantalla |
| Deslizar vertical derecha | Volumen del sistema |
| Boton PiP | Picture in Picture nativo |
| Minimizar (chevron) | Baja a mini reproductor y abre PiP |
| Boton cola | Cola manual y relacionados |
| Menu velocidad | 0.5x a 2x |
| Menu calidad | Auto, 2160p, 1440p, 1080p, 720p, 480p, 360p, 240p (segun lo que ofrezca el video) |
| Pantalla bloqueada | Play/pausa, siguiente, anterior, +-10 s, barra |

## Limites honestos

- La extraccion usa clientes de InnerTube. Si YouTube los cambia o exige atestacion, la
  reproduccion puede fallar hasta que se actualice la app.
- Los enlaces caducan (~6 h) y van firmados por IP: la app re-extrae automaticamente.
- Techo practico 1080p (las variantes 4K llegan en VP9/AV1 y AVFoundation no las decodifica
  de forma fiable).
- Sin login de cuenta, sin Premium, sin descargas, sin comentarios ni likes.
- Directos: funcionan si YouTube entrega manifiesto HLS; si no, la app lo avisa.

## Diagnostico

Ajustes > Diagnostico muestra peticiones, fallos, extracciones, ruta elegida (HLS o
composicion), reintentos, atascos, PiP y latencia, con el log exportable. Si algo falla en tu
iPhone, copia ese log y adjuntalo.
