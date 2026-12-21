# Reclovrly — Backup MySQL & PostgreSQL

Backup terjadwal ke Google Drive melalui rclone, dengan kompresi opsional dan notifikasi Telegram. Script ditujukan untuk Linux dengan Bash 4+.

Setiap target di-dump berurutan ke file privat, diverifikasi, lalu diupload. File lokal dihapus oleh `rclone move` hanya setelah file tersebut berhasil ditransfer. Retensi hanya berjalan jika semua target baru dan upload berhasil; file lama dipindahkan ke Google Drive Trash, bukan dihapus permanen.

## 1. Dependency

Contoh Debian/Ubuntu:

```bash
apt update
apt install -y bash coreutils util-linux curl unzip gzip zstd
```

Script memakai `flock`, `nice`, `ionice`, `timeout`, dan rclone. Jika zstd tidak tersedia, `COMPRESS=true` memakai gzip. Client database hanya perlu dipasang di host untuk mode `host`:

```bash
apt install -y default-mysql-client postgresql-client
```

Versi `pg_dump` harus sama atau lebih baru dari server PostgreSQL. Jika perlu, gunakan repo PGDG: https://www.postgresql.org/download/linux/

Mode `docker` memerlukan Docker CLI dan client database, `nice`, serta GNU `timeout` di dalam container. Image minimal/MariaDB yang hanya menyediakan `mariadb-dump` belum didukung. Akses Docker setara hak root; berikan hanya kepada operator tepercaya.

## 2. Install dan konfigurasi rclone

Gunakan paket tepercaya dari distribusi atau unduh installer resmi dan periksa sebelum menjalankannya sebagai root:

```bash
curl -fsS https://rclone.org/install.sh -o /tmp/install-rclone.sh
less /tmp/install-rclone.sh
bash /tmp/install-rclone.sh
rclone version
rclone config
```

Jalankan konfigurasi dan cron sebagai user yang sama. Untuk contoh ini semua perintah instalasi dijalankan sebagai root.

Buat remote `gdrive` dengan storage `drive`. Gunakan OAuth `client_id` dan `client_secret` sendiri; jangan mengandalkan client ID bersama. Panduan resmi: https://rclone.org/drive/#making-your-own-client-id

Pilih scope `drive.file` untuk membatasi akses ke file yang dibuat aplikasi. Pada server tanpa browser pilih autentikasi browser `n`, lalu jalankan perintah `rclone authorize` yang ditampilkan server di laptop. Salin token hasilnya ke server; jangan bagikan atau commit token tersebut.

```bash
rclone mkdir gdrive:backup-db
rclone lsd gdrive:
rclone config file
```

Lindungi file konfigurasi rclone dengan izin `600`. Dengan scope `drive.file`, folder yang dibuat manual lewat web mungkin tidak terlihat; biarkan rclone membuat folder agar tidak muncul duplikat.

Untuk data sensitif, gunakan remote `rclone crypt` di atas Drive dan arahkan `RCLONE_REMOTE` ke remote crypt tersebut. Kompresi bukan enkripsi. Simpan password/salt crypt serta prosedur pemulihan di tempat aman terpisah. Pastikan underlying remote tetap memakai Google Drive Trash.

## 3. User database

Gunakan user backup khusus bila memungkinkan. Contoh MySQL 8.0.20+:

```sql
CREATE USER 'backup'@'localhost' IDENTIFIED BY 'ganti-password-kuat';
GRANT SELECT, SHOW VIEW, TRIGGER, EVENT, LOCK TABLES ON *.* TO 'backup'@'localhost';
GRANT SHOW_ROUTINE ON *.* TO 'backup'@'localhost';
```

Sesuaikan host akun dengan asal koneksi; hindari `%` jika tidak perlu. Grant tersebut luas karena mendukung routines, triggers, events, dan seluruh database; sesuaikan dengan kebutuhan dan versi server.

Untuk PostgreSQL satu database, gunakan role yang dapat membaca seluruh objek yang dibackup. `pg_dumpall` termasuk roles dan biasanya memerlukan superuser. Dump satu database tidak menyertakan definisi roles global.

Koneksi lintas mesin harus berada di jaringan tepercaya dengan perlindungan TLS sesuai konfigurasi client/server. Script tidak memaksakan TLS.

## 4. Pasang script

Dari folder repository:

```bash
umask 077
install -d -m 700 /opt/db-backup /var/backups/db
install -m 700 backup-db.sh /opt/db-backup/backup-db.sh
install -m 600 .env.example /opt/db-backup/.env
nano /opt/db-backup/.env
```

Jangan menimpa `.env` yang sudah berisi konfigurasi produksi. Gunakan folder backup khusus milik user cron, tanpa symlink. Script menetapkan folder `700` dan file dump baru `600`. File lama sebelum perbaikan perlu diperiksa izinnya sendiri.

`.env` adalah kode shell yang di-`source`, bukan parser data: hanya operator tepercaya boleh mengeditnya. Jangan commit `.env`, konfigurasi rclone, dump, atau token.

## 5. Konfigurasi

Contoh minimal:

```bash
LOCAL_DIR=/var/backups/db
COMPRESS=true
RCLONE_REMOTE=gdrive:backup-db
RCLONE_BWLIMIT=5M
RETENTION_DAYS=30
DUMP_TIMEOUT=7200
UPLOAD_TIMEOUT=14400
TELEGRAM_BOT_TOKEN=
TELEGRAM_CHAT_ID=
BACKUP_TARGETS='
mysql|docker|mysql-prod|backup|ganti-password|app_db
postgres|docker|pg-prod|postgres|ganti-password|erp
'
```

| Variabel | Fungsi |
|---|---|
| `LOCAL_DIR` | Folder lokal absolut khusus backup, bukan `/` |
| `COMPRESS` | `true`: zstd atau gzip; `false`: SQL mentah |
| `RCLONE_REMOTE` | `remote:path`, file masuk subfolder hostname |
| `RCLONE_BWLIMIT` | Misalnya `5M` (5 MB/s), `0` tanpa batas |
| `RETENTION_DAYS` | Bilangan bulat positif; default 30 hari |
| `DUMP_TIMEOUT` | Batas setiap dump dalam detik; default 7200 |
| `UPLOAD_TIMEOUT` | Batas upload dan masing-masing operasi retensi dalam detik; default 14400 |
| `TELEGRAM_BOT_TOKEN`, `TELEGRAM_CHAT_ID` | Keduanya terisi untuk mengaktifkan notifikasi |
| `BACKUP_TARGETS` | Satu target per baris: `engine|mode|target|user|password|database` |

Engine: `mysql` atau `postgres`. Mode: `host` dengan `host:port`, atau `docker` dengan nama container. Database `all` berarti seluruh database. Jangan indentasi baris target; baris yang diawali `#` diabaikan. Jangan memakai `|` atau newline dalam nilai. Nama database tidak boleh mengandung `/`. Gunakan single quotes untuk blok target agar `$`, backtick, dan backslash pada password tidak dieksekusi shell; single quote di password harus di-escape dengan benar sebagai kode shell.

Contoh host: `mysql|host|127.0.0.1:3306|backup|ganti-password|app_db`. Target duplikat, konfigurasi kosong, port tidak valid, dan tujuan tanpa format remote ditolak sebelum upload.

Timeout Docker dijalankan di dalam container untuk membatasi proses dump. Timeout ini tidak membatasi Docker daemon yang macet. `flock` mencegah dua eksekusi dari file script yang sama berjalan bersamaan; jangan jadwalkan salinan script lain dengan folder/tujuan yang sama.

## 6. Notifikasi dan tes manual

Buat bot melalui BotFather, lalu isi token dan chat ID sendiri. Script mengirim status mulai, kegagalan, dan ringkasan. Pesan error dapat berisi hostname, nama database, serta detail server; gunakan chat privat yang sesuai.

Kegagalan HTTP Telegram dicatat dan tidak membatalkan backup; timeout notifikasi 10 detik. Periksa pesan benar-benar diterima saat pengujian manual.

```bash
/opt/db-backup/backup-db.sh
echo "exit: $?"
rclone ls gdrive:backup-db
ls -la /var/backups/db
```

Exit `0` berarti dump, verifikasi, finalisasi, upload, dan retensi berhasil. Exit nonzero berarti gagal atau run dilewati karena lock. Verifikasi memeriksa dekompresi dan penanda akhir dump, bukan seluruh kebenaran data; tes restore tetap wajib.

Pada upload parsial, sebagian file mungkin sudah ada di Drive dan sudah dihapus lokal. Hanya file yang belum berhasil terupload tetap lokal dan dicoba lagi pada run berikutnya. Retensi tidak dijalankan saat ada kegagalan dump/upload. Pantau ruang disk lokal jika upload terus gagal.

Retensi hanya menyentuh file dump berawalan hostname yang sama di folder tujuan teratas. File melebihi umur retensi dipindahkan ke Trash; Trash masih memakai kuota sampai dibersihkan. Perubahan hostname memerlukan pemeriksaan backup lama secara manual.

## 7. Cron dan log

Periksa timezone dengan `timedatectl`. Lindungi log yang sudah ada sebelum memasang cron:

```bash
touch /var/log/db-backup.log
chmod 600 /var/log/db-backup.log
crontab -e
```

Jam 01:00 pada server `Asia/Jakarta`:

```cron
0 1 * * * umask 077; /opt/db-backup/backup-db.sh >> /var/log/db-backup.log 2>&1
```

Jika server UTC, 01:00 WIB sama dengan 18:00 UTC:

```cron
0 18 * * * umask 077; /opt/db-backup/backup-db.sh >> /var/log/db-backup.log 2>&1
```

Periksa `crontab -l`. Contoh isi `/etc/logrotate.d/db-backup`:

```text
/var/log/db-backup.log {
    monthly
    rotate 6
    compress
    missingok
    notifempty
    create 0600 root root
}
```

Sesuaikan owner log bila tidak menjalankan cron sebagai root.

## 8. Restore

Selalu restore ke server/container terpisah terlebih dahulu. Dump SQL adalah kode yang akan dieksekusi: gunakan hanya backup dari sumber tepercaya. Siapkan folder privat dan periksa exit status seluruh pipeline:

```bash
umask 077
install -d -m 700 /var/backups/restore
rclone copy gdrive:backup-db/NAMA_HOST/NAMA_FILE.sql.zst /var/backups/restore/
set -o pipefail
```

Ganti `zstd -dc` dengan `gzip -dc` untuk `.gz`, atau `cat` untuk `.sql`.

### MySQL

Untuk host, siapkan login path yang dilindungi agar password tidak masuk argv atau riwayat shell:

```bash
mysql_config_editor set --login-path=restore --host=127.0.0.1 --user=root --password
zstd -dc /var/backups/restore/file.sql.zst | mysql --login-path=restore
echo "exit: $?"
```

Untuk container, baca password interaktif lalu teruskan melalui environment:

```bash
read -rs -p 'Password MySQL: ' MYSQL_PWD; printf '\n'
export MYSQL_PWD
zstd -dc /var/backups/restore/file.sql.zst | docker exec -i -e MYSQL_PWD mysql-prod mysql -u root
status=$?
unset MYSQL_PWD
printf 'exit: %s\n' "$status"
```

Environment masih dapat dibaca administrator/proses berhak; tidak ada password literal dalam argv.

### PostgreSQL satu database

Siapkan semua roles pemilik/grantee yang disebut dump terlebih dahulu. Contoh jika pemiliknya `app_owner`:

```bash
createuser -h 127.0.0.1 -U postgres app_owner
createdb -h 127.0.0.1 -U postgres -O app_owner erp
zstd -dc /var/backups/restore/file.sql.zst | psql -X -v ON_ERROR_STOP=1 -h 127.0.0.1 -U postgres -d erp
echo "exit: $?"
```

Gunakan `.pgpass` dengan izin `600` atau autentikasi interaktif yang sesuai. Jangan mengabaikan error role/ownership.

### PostgreSQL `all`

Restore ke cluster kosong dengan bootstrap superuser berbeda dari roles sumber, misalnya `restore_admin`. Jika sumber memiliki role `postgres`, bootstrap tujuan dengan nama `postgres` bisa menyebabkan error role duplikat. Pastikan role bootstrap tidak termasuk dump.

```bash
zstd -dc /var/backups/restore/file.sql.zst | psql -X -v ON_ERROR_STOP=1 -h 127.0.0.1 -U restore_admin -d postgres
# Alternatif container:
zstd -dc /var/backups/restore/file.sql.zst | docker exec -i pg-restore psql -X -v ON_ERROR_STOP=1 -U restore_admin -d postgres
```

`-X` mengabaikan konfigurasi psql lokal; `ON_ERROR_STOP=1` membuat error SQL menghasilkan exit nonzero. Restore yang gagal dapat meninggalkan data parsial: ulangi dari target kosong, bukan menimpa produksi.

## 9. Batas konsistensi dan pengujian

MySQL `--single-transaction` konsisten untuk tabel transaksional seperti InnoDB, bukan MyISAM. Hindari perubahan schema/DDL saat dump. Backup `all` tidak menjamin snapshot lintas database yang serentak. File footer lengkap tidak membuktikan semua data benar atau melindungi dari perubahan file yang disengaja.

Jalankan regresi tanpa layanan eksternal:

```bash
bash -n backup-db.sh
python -m unittest discover -s tests -v
```

Pengujian lokal nyata menggunakan PostgreSQL 17 dan MySQL 8.4: satu database dalam SQL/gzip/zstd serta seluruh database dalam zstd, dengan perbandingan data dan schema, sequences/auto-increment, triggers, constraints, routines/events, serta roles/accounts untuk dump `all`. Arsip terpotong dan password MySQL salah juga diuji. Fixture, dump, dan kredensial pengujian tidak disertakan repository.

Pengiriman nyata rclone/Google Drive dan Telegram belum diuji otomatis; verifikasi manual sebelum mengaktifkan cron produksi. Jadwalkan tes restore berkala dan simpan salinan pemulihan terpisah.

## Troubleshooting

| Gejala | Penyebab & tindakan |
|---|---|
| Verifikasi gagal | Arsip korup/terpotong atau penanda akhir dump hilang; file tidak difinalisasi |
| Run dilewati | Lock masih dipegang eksekusi sebelumnya; periksa durasi/proses tanpa memaksa membunuhnya |
| `timeout: command not found` | Pasang GNU coreutils pada host/container |
| `mysqldump: command not found` | Client belum tersedia atau image hanya menyediakan `mariadb-dump` |
| `server version mismatch` | Client PostgreSQL lebih lama dari server |
| `Access denied` | Cek password, grant, dan host akun MySQL |
| `didn't find section in config file` | User cron berbeda dari user konfigurasi rclone |
| Upload gagal | Periksa file yang masih lokal, kuota, autentikasi, dan log rclone |
| Notifikasi gagal | Periksa token/chat ID, jaringan, dan respons Telegram secara manual |
