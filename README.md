# Lumen — YouTube sin anuncios para iPhone

Aplicación web progresiva (PWA) con estética **Apple Liquid Glass**, diseñada para iPhone con **tu cuenta de Google conectada**, **YouTube Shorts**, **Capítulos/Secciones con miniaturas**, **Picture-in-Picture (PiP)**, **Solo Audio en segundo plano**, **Comentarios**, **SponsorBlock** y **cero anuncios**.

## Despliegue gratuito en la nube (URL HTTPS limpia para tu iPhone)

El proyecto ya incluye `render.yaml`, `Dockerfile` y `fly.toml` listos para desplegarse gratis y tener una URL limpia como `https://lumen-video.onrender.com`:

### Opción A — Render (Gratis, 2 minutos, sin tarjeta)
1. Sube esta carpeta a un repositorio privado o público en GitHub.
2. Entra en [dashboard.render.com](https://dashboard.render.com) → **New + → Blueprint** (o **Web Service**).
3. Selecciona tu repositorio `lumen`: Render detectará automáticamente [render.yaml](render.yaml), instalará dependencias y te dará tu URL HTTPS limpia (por ejemplo `https://lumen-video.onrender.com`).

### Opción B — Fly.io / Railway (con `Dockerfile`)
- **Fly.io:** `fly launch` dentro de esta carpeta (usa [fly.toml](fly.toml), región Madrid `mad`).
- **Railway:** Conecta el repositorio de GitHub y desplegará automáticamente usando el `Dockerfile`.

## Instalar Lumen como App en tu iPhone
1. Abre tu URL HTTPS de Lumen en **Safari**.
2. Pulsa **Compartir → Añadir a pantalla de inicio**.
3. Abre **Lumen** desde el icono de tu pantalla de inicio, ve a **Tú → Conectar cuenta de Google** e introduce el código en `google.com/device` para traer tu feed **"Para ti"**, tus suscripciones, historial y listas sin anuncios.

## Ejecución local
```bash
npm install
npm start
```
