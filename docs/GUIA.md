# Lumen — Guía funcional (v5.1.0)

Cliente personal de YouTube sin anuncios. Repositorio: `ventoaureo2022-alt/lumen`.
Última build publicada: **5.1.0 (build 59)** · Release: `v5.1-ios` · `Lumen.ipa` sin firmar para Sideloadly.

## Arquitectura en una página

- **Navegador**: `YouTubeWebView` (`WKWebView`) carga `https://m.youtube.com` con inyección de
  `AdBlockEngine` (bloqueo de anuncios, guard de audio, router de rutas y gestión de Shorts).
- **Reproductor**: UN único `LumenEmbedEngine` (`WKWebView` aislado) que carga
  `https://www.youtube-nocookie.com/embed/{id}` y se controla con el bridge JS
  (`LumenCoreTypes.buildEmbedBridgeScript`). **Nunca se reparenta**: vive en una sola instancia de
  `LumenPlayerView` montada en la raíz de `ContentView`; solo cambia su `frame`.
  (Reparentar un `WKWebView` corrompe el grafo de gestos de UIKit y provoca
  `NSInternalInconsistencyException: Invalid parameter not satisfying: targetNode`.)
- **Estado**: `LumenPlaybackEngine.shared` (singleton, sin `@MainActor` de clase) + `LumenLocalStore`
  (historial y suscripciones locales en JSON) + `LumenWebModel` (navegación/UI).

## Gestos sobre el vídeo

| Gesto | Acción |
|---|---|
| Toque | Mostrar / ocultar HUD |
| Doble toque izquierda / derecha | −10 s / +10 s |
| Deslizar arriba | Pantalla completa |
| Deslizar abajo | PiP (si WebKit lo concede; si no, mini reproductor) |
| **Mantener pulsado** | **2× mientras mantienes** (al soltar vuelve a la velocidad elegida) |
| Salir de la app (gesto Home) | Sin PiP garantizado: WebKit exige gesto dentro de la página; solo el ajuste de iOS "Iniciar PiP automáticamente" puede moverlo |
| Bloquear la app | Sin PiP; se guarda el segundo exacto |

Los gestos se detectan **dentro de la página** (escudo `div#lumen-gesture-shield`, `pointer-events:auto`).
Es la única vía con activación de usuario real: `evaluateJavaScript` no la transporta y WebKit
rechaza el PiP solicitado desde nativo (`fullscreenPermitted` exige gesto en el documento).

## Secciones y su lógica

| Elemento | Qué hace de verdad |
|---|---|
| Inicio / Shorts / Suscripciones / Biblioteca | Navegan la web; con sesión iniciada, Suscripciones y Biblioteca van a `/feed/subscriptions` y `/feed/library` reales |
| Buscador | Sugerencias vía `suggestqueries.google.com` y búsqueda en `m.youtube.com` |
| Ajustes → Cuenta de Google | Login real en hoja con `WKWebsiteDataStore.default()` (mismo cookie jar); detecta `LOGIN_INFO`/`SID`/`SAPISID`/`__Secure-*PSID` y `ytcfg LOGGED_IN` |
| Calidad | Envía la petición a la IFrame API y **muestra la resolución real** del decoder (`Auto` cuando decide AVFoundation) |
| Velocidad | `setPlaybackRate` del player |
| SponsorBlock | Salta patrocinadores con la API pública |
| Capítulos | Lee los marcadores de capítulo del creador (`ytInitialPlayerResponse`) y los pinta como segmentos sobre la barra de progreso; degrada a "sin capítulos" si YouTube los niega |
| PiP al salir de la app | Pide al sistema PiP automático al pasar a segundo plano; sin gesto no hay PiP garantizable |
| Audio del navegador en segundo plano | Gobierna los manejadores de visibilidad de la página web |
| Temporizador | Pausa la reproducción al agotarse |
| Diagnóstico | Copia el anillo de logs (incluye `PREVIOUS CRASH` si la app se cerró) |

## Límites reales de iOS (no son bugs)

1. **Vídeo con pantalla bloqueada sin PiP**: WebKit pausa el `<video>` al suspenderse la app. Con PiP
   activo sí continúa; sin PiP, Lumen guarda el segundo exacto y reanuda al volver.
2. **Calidad forzada en HLS/MSE**: AVFoundation decide la rendition; la píldora informa la real.
3. **PiP sin gesto**: WebKit exige activación de usuario **dentro** de la página web y el gesto Home
   nunca la concede. Al salir de la app Lumen solicita el PiP automático del sistema y **verifica**
   `webkitPresentationMode`; si iOS no lo concede (ajuste `Ajustes → General → Picture in Picture →
   Iniciar PiP automáticamente`), no hay PiP sin un gesto en la página. Eso no se puede puentear desde
   la app: no es una decisión de diseño.
4. **Transición PiP ↔ app**: WebKit mueve los fotogramas entre la capa inline y la ventana flotante.
   Lumen no redimensiona el `WKWebView`, no fuerza `play()` y desactiva watchdog/negro durante 2,6 s
   para no convertir ese cambio de capa en un parón.

## Cómo leer un Diagnóstico

`Ajustes → Diagnóstico de reproducción → Copiar`. Líneas clave:

| Línea | Significado |
|---|---|
| `env … insets=…` | Modelo, iOS, pantalla, safe insets y RAM reales |
| `first frame … ms` | Coste de arranque medido de verdad |
| `player rect … mode=… insets=…` | Geometría aplicada al reproductor en cada modo |
| `player bootstrapped` | El player está listo (evita el guard de 14 s) |
| `page gestures alive` | La capa de gestos in-page entrega eventos |
| `pip diag {…}` | `supported`, `hasBeenActive`, `armed`, `mode` |
| `autoPiP … mode=…` | Veredicto real del intento de PiP al salir de la app |
| `postPiP resume …` | Cómo volvió el vídeo de PiP (`already-playing` = sin parón) |
| `speedBoost 2x/off base=…` | Se activó/desactivó la pulsación larga 2× |
| `PiP entered / rejected` | Resultado real del PiP |
| `PREVIOUS CRASH …` | Excepción nativa de la sesión anterior |

## Compilar y publicar

```powershell
git -C <repo> fetch origin main
git -C <repo> worktree add --detach <wt> origin/main
# copiar ios/ y .github/workflows/build-ios.yml
git -C <wt> commit -am "…"; git -C <wt> push origin HEAD:main
# CI: macos-15 + XcodeGen + Xcode 16, warnings-as-errors, 6 checks, publica Lumen.ipa en la release v5.1-ios
```
Nunca hacer `git push` desde la `main` local antigua (historial con binarios >100 MB): usar siempre el worktree.
