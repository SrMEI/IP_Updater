# Manual de usuario: laboratorio del Actualizador de IP

Este manual explica cómo preparar y utilizar el laboratorio del Actualizador
de IP V18 en una máquina virtual Debian 13. Los espacios entre corchetes son
propuestas para que añadas tus propias fotografías.

## 1. Qué vas a probar

La VM ejecuta Apache, PHP, MariaDB, WordPress y Moodle. El actualizador detecta
la IPv4 de la máquina y modifica las URL web de las aplicaciones cuando cambia.
La conexión a MariaDB debe seguir usando `localhost`; no se debe sustituir por
la dirección IP de la VM.

**[Fotografía 1: Vista general de la VM Debian en VirtualBox.]**

## 2. Requisitos

- Windows con Oracle VirtualBox y Vagrant instalados.
- Conexión a Internet durante la primera preparación.
- Espacio en disco suficiente para Debian y los snapshots.

## 3. Preparar las credenciales

Abre PowerShell en la carpeta del laboratorio y crea el archivo local de
credenciales:

```powershell
Copy-Item .env.example .env
notepad .env
```

Define contraseñas distintas, solo para el laboratorio, de al menos 16
caracteres. Se admiten letras, números y `_@#%+=.,:/-`. No uses contraseñas
reales ni compartas el archivo `.env`; está excluido de Git.
Conserva el mismo archivo mientras exista la VM. Para cambiar las credenciales,
elimina y vuelve a crear la máquina virtual.

**[Fotografía 2: Archivo `.env.example` preparado para copiar, sin mostrar valores privados.]**

## 4. Crear e iniciar la VM

Desde PowerShell, en la carpeta del proyecto:

```powershell
vagrant up
vagrant status
vagrant ssh
```

La primera ejecución descarga Debian e instala los paquetes y aplicaciones;
puede tardar varios minutos. Escribe `exit` para salir de Debian.

**[Fotografía 3: Finalización de `vagrant up`.]**
**[Fotografía 4: Terminal abierto dentro de Debian.]**

En Windows, abre:

- WordPress: <http://127.0.0.1:8080/>
- Moodle: <http://127.0.0.1:8080/moodle/>

Las credenciales de administración son las que configuraste en `.env`.

**[Fotografía 5: Página de WordPress.]**
**[Fotografía 6: Página de Moodle.]**

## 5. Crear un snapshot

Antes de probar una instalación, actualización o desinstalación, guarda un
estado al que puedas volver:

```powershell
vagrant snapshot save estado-inicial
vagrant snapshot list
```

**[Fotografía 7: Snapshot visible en Vagrant o VirtualBox.]**

## 6. Ejecutar el Actualizador V18

En la VM, ejecuta el instalador como administrador:

```bash
sudo bash /usr/local/src/actualizador_de_IP.sh
```

El menú principal permite instalar o borrar el actualizador. Si detecta una
instalación anterior, ofrece actualizar conservando sus credenciales y backups,
o eliminar el actualizador e instalarlo desde cero. En ambos casos las
aplicaciones, sus bases de datos y los backups se conservan; las credenciales
se validan antes de retirar la instalación anterior.

**[Fotografía 8: Menú principal del Actualizador V18.]**
**[Fotografía 9: Mensaje de instalación completada.]**

En un escritorio con VirtualBox Guest Additions, la ventana de URLs recuerda
activar el portapapeles bidireccional desde **Dispositivos > Portapapeles
compartido** para poder copiar los enlaces.

Para consultar el estado:

```bash
sudo /usr/local/sbin/actualizador_de_IP --diagnostico
sudo systemctl status update-ip-webapp.service --no-pager
```

El informe se guarda en `/root/diagnostico_ip_webapp.txt`. Comprueba que ambas
aplicaciones conservan el host SQL local:

```bash
grep DB_HOST /var/www/wordpress/wp-config.php
grep dbhost /var/www/html/moodle/config.php
```

**[Fotografía 10: Diagnóstico y comprobación de `localhost`.]**

## 7. Actualizar y probar el cambio de IP

La actualización manual se ejecuta con:

```bash
sudo /usr/local/sbin/actualizador_de_IP --actualizar
```

También se puede reiniciar el servicio `oneshot`:

```bash
sudo systemctl restart update-ip-webapp.service
sudo journalctl -u update-ip-webapp.service --no-pager
```

El servicio no permanece ejecutándose continuamente; se activa al arrancar o
cuando se solicita. Los backups de configuración y base de datos con más de 14
días se eliminan al ejecutarse el servicio. La prueba automatizada crea una URL
antigua de laboratorio, ejecuta el actualizador y comprueba que WordPress y
Moodle queden con la IP vigente.

**[Fotografía 11: URL anterior y resultado de la actualización.]**

## 8. Ejecutar las pruebas

Después de instalar el actualizador, dentro de Debian ejecuta:

```bash
sudo bash /vagrant/tests/run_all.sh
```

El runner comprueba las aplicaciones, credenciales, estado del actualizador y
cambio de URL. Los informes están en `/vagrant/logs/`, que corresponde a la
carpeta `logs` de Windows.

La prueba de desinstalación es independiente y debe ejecutarse al final, tras
crear un snapshot:

```bash
sudo bash /vagrant/tests/test_desinstalacion.sh
```

**[Fotografía 12: Resultado de las pruebas, sin mostrar credenciales.]**

## 9. Restaurar o eliminar la VM

Para restaurar el snapshot:

```powershell
vagrant halt
vagrant snapshot restore estado-inicial
vagrant up
```

Para apagar y conservar la VM, ejecuta `vagrant halt`. Para eliminar la VM y
sus discos, ejecuta `vagrant destroy -f`. Esto no elimina los archivos del
proyecto en Windows.

**[Fotografía 13: VM detenida o eliminada.]**

## 10. Solución de problemas y seguridad

- Si Vagrant indica que la VM está bloqueada, espera a que termine cualquier
  operación de VirtualBox y consulta `vagrant status`.
- Si una aplicación redirige a la IP NAT interna de Debian, es un problema de
  acceso web. No cambies `DB_HOST` para resolverlo.
- Si falla el servicio, consulta `systemctl status` y `journalctl` para
  `update-ip-webapp.service`.
- No ejecutes estas pruebas sobre un servidor productivo.
- No publiques `.env`, contraseñas, claves, capturas con datos personales ni
  direcciones de redes privadas.
- Antes de compartir imágenes, revisa que no aparezcan nombres de usuario,
  rutas locales, direcciones IP ni credenciales.
