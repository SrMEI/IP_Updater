# Laboratorio del Actualizador de IP

Entorno reproducible para comprobar el Actualizador de IP V17 en Debian 13 con
systemd, Apache, PHP, MariaDB, WordPress y Moodle.

## Requisitos

- Windows con Oracle VirtualBox y Vagrant instalados.
- Conexión a Internet para descargar la máquina y los paquetes.
- Al menos 4 GB de memoria disponibles para la VM.

## Preparar el laboratorio

Desde PowerShell, en la carpeta del proyecto:

```powershell
Copy-Item .env.example .env
notepad .env
```

Sustituye ambos valores de contraseña por credenciales de laboratorio únicas
(mínimo 16 caracteres; solo letras, números y `_@#%+=.,:/-`). No reutilices
contraseñas reales. El archivo `.env` está excluido de Git.

Inicia la máquina y provisiona la pila:

```powershell
vagrant up
vagrant ssh
```

La primera provisión puede tardar varios minutos. La VM conserva sus datos al
volver a ejecutar `vagrant provision`; no elimina bases de datos ni reinstala
aplicaciones que ya estén configuradas. Conserva el mismo `.env` mientras exista
la VM; para cambiar credenciales, destruye y vuelve a crear el laboratorio.

Desde Windows:

- WordPress: <http://127.0.0.1:8080/>
- Moodle: <http://127.0.0.1:8080/moodle/>

Las credenciales de administrador son las definidas en `.env`. MariaDB solo
escucha localmente dentro de la VM.

## Usar el actualizador

Dentro de Debian, el instalador está en `/usr/local/src/actualizador_de_IP-V17.sh`:

```bash
sudo bash /usr/local/src/actualizador_de_IP-V17.sh
```

También se pueden ejecutar sus acciones instaladas:

```bash
sudo /usr/local/sbin/actualizador_de_IP --diagnostico
sudo /usr/local/sbin/actualizador_de_IP --actualizar
sudo /usr/local/sbin/actualizador_de_IP --desinstalar
```

La actualización de IP modifica las URL web, no la conexión SQL. WordPress y
Moodle deben conservar `localhost` como host de MariaDB.

## Pruebas

Instala el actualizador desde el menú antes de ejecutar las pruebas que lo
requieren. Desde la VM:

```bash
sudo bash /vagrant/tests/run_all.sh
```

El runner comprueba instalación de aplicaciones, credenciales, actualización
y sustitución de una URL antigua por la IP vigente. Los resultados se guardan
en `logs/`. La desinstalación del actualizador no se incluye en el runner:
ejecuta `sudo bash /vagrant/tests/test_desinstalacion.sh` al final y solo tras
crear un snapshot.

Para preparar un punto de restauración desde Windows:

```powershell
vagrant snapshot save estado-inicial
```

## Migración histórica V5#3 → V17

`legacy/actualizador_de_IP-V5_3-lab.sh` es una fixture de laboratorio. Usa las
credenciales locales de `.env` para generar la configuración antigua y permite
probar la recuperación de credenciales de V17 sin ejecutar el script generado.
No contiene las credenciales de ningún servidor real.

El informe más reciente está en
[`reports/resultados_pruebas_V17.txt`](reports/resultados_pruebas_V17.txt).
Los informes V15 conservan evidencia histórica y no representan una ejecución
nueva de V17.

## Estructura

- `actualizador_de_IP-V17.sh`: instalador actual.
- `provision.sh`, `Vagrantfile`: construcción de la VM.
- `tests/`: pruebas automatizadas no destructivas y prueba de desinstalación separada.
- `docs/`: manual de usuario en Markdown.
- `legacy/`: versiones históricas conservadas como referencia.
- `reports/`: informes consolidados de pruebas anteriores.

No uses las credenciales o esta VM en producción. No publiques `.env`, claves,
capturas con datos personales ni información de un servidor real.
