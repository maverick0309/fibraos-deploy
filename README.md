# FibraOS — instalador

Necesitas el **token de solo lectura** que te entregamos.

## Instalar (como root)

La misma orden vale en los dos sitios, y ella sola reconoce dónde está:

- **Host Proxmox:** crea un contenedor nuevo con FibraOS dentro.
- **Servidor Debian o Ubuntu:** instala FibraOS en ese mismo servidor. Antes de tocar nada comprueba que está libre; si no, lo dice y para.

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/maverick0309/fibraos-deploy/main/install.sh)"
```

## Actualizar

En el servidor de FibraOS (o dentro de su contenedor), como root:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/maverick0309/fibraos-deploy/main/update.sh)"
```

O desde el host Proxmox:

```bash
pct exec <CTID> -- bash -c "$(curl -fsSL https://raw.githubusercontent.com/maverick0309/fibraos-deploy/main/update.sh)"
```

La documentación completa está dentro de tu instalación: `/opt/fibraos/INSTALL.md` y `/opt/fibraos/CHANGELOG.md`.
