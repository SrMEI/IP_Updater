# User Manual: IP Updater Lab

This manual explains how to prepare and use the IP Updater V18 lab in a Debian
13 virtual machine. Bracketed sections are suggestions for photos you can add.

## 1. What you will test

The VM runs Apache, PHP, MariaDB, WordPress, and Moodle. The updater detects the
machine's IPv4 address and changes the applications' web URLs when it changes.
The MariaDB connection must continue to use `localhost`; do not replace it with
the VM's IP address.

**[Screenshot 1: Overview of the Debian VM in VirtualBox.]**

## 2. Requirements

- Windows with Oracle VirtualBox and Vagrant installed.
- Internet access during the initial setup.
- Enough disk space for Debian and snapshots.

## 3. Prepare the credentials

Open PowerShell in the lab folder and create the local credentials file:

```powershell
Copy-Item .env.example .env
notepad .env
```

Set different passwords for the lab only, at least 16 characters long. Letters,
numbers, and `_@#%+=.,:/-` are allowed. Do not use real passwords or share the
`.env` file; it is excluded from Git. Keep the same file while the VM exists.
To change the credentials, delete and recreate the virtual machine.

**[Screenshot 2: `.env.example` ready to copy, with no private values shown.]**

## 4. Create and start the VM

From PowerShell, in the project folder:

```powershell
vagrant up
vagrant status
vagrant ssh
```

The first run downloads Debian and installs the packages and applications; it
may take several minutes. Type `exit` to leave Debian.

**[Screenshot 3: `vagrant up` completed.]**
**[Screenshot 4: Terminal open inside Debian.]**

In Windows, open:

- WordPress: <http://127.0.0.1:8080/>
- Moodle: <http://127.0.0.1:8080/moodle/>

Administrator credentials are the values you set in `.env`.

**[Screenshot 5: WordPress page.]**
**[Screenshot 6: Moodle page.]**

## 5. Create a snapshot

Before testing installation, updating, or uninstallation, save a state you can
return to:

```powershell
vagrant snapshot save initial-state
vagrant snapshot list
```

**[Screenshot 7: Snapshot visible in Vagrant or VirtualBox.]**

## 6. Run IP Updater V18

In the VM, run the installer as an administrator:

```bash
sudo bash /usr/local/src/actualizador_de_IP.sh
```

The main menu lets you install or remove the updater. If it detects an earlier
installation, it offers to update while keeping its credentials and backups,
or remove the updater and perform a clean installation. In either case,
WordPress, Moodle, their databases, and backups are preserved; credentials are
validated before the existing installation is removed.

**[Screenshot 8: IP Updater V18 main menu.]**
**[Screenshot 9: Installation completed message.]**

On a desktop with VirtualBox Guest Additions, the URL window reminds you to
enable bidirectional clipboard from VirtualBox's **Devices > Shared Clipboard**
menu so you can copy the links.

To check the status:

```bash
sudo /usr/local/sbin/actualizador_de_IP --diagnostico
sudo systemctl status update-ip-webapp.service --no-pager
```

The report is saved to `/root/diagnostico_ip_webapp.txt`. Check that both
applications still use the local SQL host:

```bash
grep DB_HOST /var/www/wordpress/wp-config.php
grep dbhost /var/www/html/moodle/config.php
```

**[Screenshot 10: Diagnostic report and `localhost` check.]**

## 7. Update and test an IP change

Run a manual update with:

```bash
sudo /usr/local/sbin/actualizador_de_IP --actualizar
```

You can also restart the `oneshot` service:

```bash
sudo systemctl restart update-ip-webapp.service
sudo journalctl -u update-ip-webapp.service --no-pager
```

The service does not run continuously; it is triggered at startup or on
request. Configuration and database backups older than 14 days are removed
when the service runs. The automated test creates an old lab URL, runs the
updater, and checks that WordPress and Moodle end up using the current IP.

**[Screenshot 11: Previous URL and update result.]**

## 8. Run the tests

After installing the updater, run this inside Debian:

```bash
sudo bash /vagrant/tests/run_all.sh
```

The runner checks the applications, credentials, updater status, and URL
change. Reports are in `/vagrant/logs/`, which corresponds to the Windows
`logs` folder.

The uninstallation test is separate and should be run last, after creating a
snapshot:

```bash
sudo bash /vagrant/tests/test_desinstalacion.sh
```

**[Screenshot 12: Test results, with no credentials visible.]**

## 9. Restore or delete the VM

To restore the snapshot:

```powershell
vagrant halt
vagrant snapshot restore initial-state
vagrant up
```

To shut down and keep the VM, run `vagrant halt`. To delete the VM and its
disks, run `vagrant destroy -f`. This does not delete the project files from
Windows.

**[Screenshot 13: VM stopped or deleted.]**

## 10. Troubleshooting and security

- If Vagrant reports that the VM is locked, wait for any VirtualBox operation
  to finish and check `vagrant status`.
- If an application redirects to Debian's internal NAT IP, this is a web
  access issue. Do not change `DB_HOST` to fix it.
- If the service fails, check `systemctl status` and `journalctl` for
  `update-ip-webapp.service`.
- Do not run these tests on a production server.
- Do not publish `.env`, passwords, keys, screenshots with personal data, or
  private network addresses.
- Before sharing images, check that they do not reveal usernames, local paths,
  IP addresses, or credentials.
