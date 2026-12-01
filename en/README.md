# IP Updater Lab

Reproducible environment for testing IP Updater V18 on Debian 13 with systemd,
Apache, PHP, MariaDB, WordPress, and Moodle.

## Requirements

- Windows with Oracle VirtualBox and Vagrant installed.
- Internet access to download the virtual machine and packages.
- At least 4 GB of memory available for the VM.

## Prepare the lab

In PowerShell, from this project folder:

```powershell
Copy-Item .env.example .env
notepad .env
```

Replace both password values with unique lab-only credentials (at least 16
characters; use only letters, numbers, and `_@#%+=.,:/-`). Do not reuse real
passwords. The `.env` file is excluded from Git.

Start and provision the machine:

```powershell
vagrant up
vagrant ssh
```

The first provisioning run may take several minutes. The VM preserves its data
when `vagrant provision` is run again; it does not delete databases or reinstall
applications that are already configured. Keep the same `.env` while the VM
exists. To change credentials, destroy and recreate the lab.

From Windows:

- WordPress: <http://127.0.0.1:8080/>
- Moodle: <http://127.0.0.1:8080/moodle/>

Administrator credentials are the values defined in `.env`. MariaDB listens
only locally inside the VM.

## Use the updater

Inside Debian, the installer is at `/usr/local/src/actualizador_de_IP.sh`:

```bash
sudo bash /usr/local/src/actualizador_de_IP.sh
```

You can also run its installed actions:

```bash
sudo /usr/local/sbin/actualizador_de_IP --diagnostico
sudo /usr/local/sbin/actualizador_de_IP --actualizar
sudo /usr/local/sbin/actualizador_de_IP --desinstalar
```

The installer menu detects an existing updater and offers to update it while
keeping its configuration, or remove it and perform a clean installation. SQL
credentials are validated before an existing installation is removed. Updater
backups older than 14 days are deleted when its service runs. An IP update
changes web URLs, not the SQL connection. WordPress and Moodle must keep
`localhost` as their MariaDB host. On a desktop, when VirtualBox Guest Additions
are available, the URL window reminds you to enable bidirectional clipboard to
copy the links.

## Tests

Install the updater from its menu before running the tests that require it.
From the VM:

```bash
sudo bash /vagrant/tests/run_all.sh
```

The test runner checks application installation, credentials, updater status,
and replacement of an old URL with the current IP. Results are saved in
`logs/`. Updater uninstallation is not part of the runner: run
`sudo bash /vagrant/tests/test_desinstalacion.sh` at the end, and only after
creating a snapshot.

To create a restore point from Windows:

```powershell
vagrant snapshot save initial-state
```

## Historical V5#3 to V18 migration

`legacy/actualizador_de_IP-V5_3-lab.sh` is a lab fixture. It uses local `.env`
credentials to generate the old configuration and lets you test credential
recovery without executing the generated script. It contains no credentials
for any real server.

The latest report is
[`reports/resultados_pruebas_V18.txt`](reports/resultados_pruebas_V18.txt).
The V15 and V17 reports preserve historical evidence.

## Project structure

- `actualizador_de_IP.sh`: current installer (version is stated in its header).
- `provision.sh`, `Vagrantfile`: VM setup.
- `tests/`: automated installation, IP-change, credential, backup-retention,
  and Guest Additions checks; the destructive uninstallation test is separate.
- `docs/`: Markdown user manual.
- `legacy/`: historical versions retained for reference.
- `reports/`: consolidated reports from previous test runs.

Do not use these credentials or this VM in production. Do not publish `.env`,
keys, screenshots with personal data, or information from a real server.
