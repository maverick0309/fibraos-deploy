# FibraOS — instalador

Necesitas el **token de solo lectura** que te entregamos.

## Instalar (en el host Proxmox, como root)

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/maverick0309/fibraos-deploy/main/install.sh)"
```

## Actualizar

Dentro del contenedor, como root:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/maverick0309/fibraos-deploy/main/update.sh)"
```

O desde el host Proxmox:

```bash
pct exec <CTID> -- bash -c "$(curl -fsSL https://raw.githubusercontent.com/maverick0309/fibraos-deploy/main/update.sh)"
```

La documentación completa está dentro de tu instalación: `/opt/fibraos/INSTALL.md` y `/opt/fibraos/CHANGELOG.md`.
