# Reclovrly

Backup database **MySQL dan PostgreSQL** dari host atau container Docker ke **Google Drive melalui rclone**, dengan kompresi opsional, retensi, dan notifikasi Telegram. Dirancang untuk dijalankan berkala melalui cron di Linux.

**Status:** backup–restore database dummy sudah diuji dan lulus pada versi yang disebut di bawah. Upload Google Drive, retensi nyata di Drive, dan pengiriman Telegram belum diuji langsung; verifikasi manual sebelum mengaktifkan cron produksi.

## Isi repository

| File | Kegunaan |
|---|---|
| [backup-db.sh](backup-db.sh) | Script backup utama |
| [.env.example](.env.example) | Template konfigurasi tanpa kredensial asli |
| [tests/test_backup.py](tests/test_backup.py) | Tes regresi tanpa koneksi ke layanan eksternal |
| [.gitignore](.gitignore) | Mengabaikan konfigurasi rahasia, dump, log, dan cache Python |

Restore dilakukan melalui client database sesuai panduan, bukan otomatis oleh script ini.

## Fitur utama

- Mendukung MySQL dan PostgreSQL, satu database atau seluruh database (`all`).
- Target `host` memakai `host:port`; target `docker` memakai nama container.
- Kompresi zstd jika tersedia, fallback gzip, atau SQL tanpa kompresi.
- Dump berurutan dengan prioritas CPU rendah; operasi host juga memakai prioritas I/O rendah.
- Folder backup lokal `700` dan dump baru `600` melalui `umask 077`.
- Validasi konfigurasi, target duplikat, mode, port, dan dependency sebelum backup/upload.
- Lock `flock` untuk mencegah eksekusi bersamaan dari file script yang sama.
- Timeout dump/upload, penanganan kegagalan finalisasi, dan notifikasi opsional.
- Retensi dilewati jika ada target baru atau upload yang gagal.

## Alur backup

1. Membaca `.env`, memvalidasi konfigurasi, dan memperoleh lock.
2. Menulis dump ke file sementara `.part`.
3. Memeriksa keberhasilan dump, dekompresi, dan penanda akhir SQL.
4. Mengganti nama file menjadi dump final hanya jika verifikasi berhasil.
5. Menjalankan `rclone move` untuk dump final berawalan hostname yang sama di folder lokal teratas; file lokal dihapus hanya setelah file tersebut berhasil ditransfer.
6. Jika semua target baru dan upload berhasil, memindahkan backup yang melebihi `RETENTION_DAYS` ke Google Drive Trash.

Tujuan remote berbentuk `remote:path/<hostname>/`. File yang belum berhasil terupload tetap lokal untuk dicoba pada run berikutnya; upload parsial dapat membuat sebagian file sudah berada di Drive dan tidak lagi ada di lokal. File lain dan `.part` tidak ikut diupload.

Exit `0` berarti operasi backup utama berhasil. Exit nonzero berarti ada kegagalan atau run dilewati karena lock. Kegagalan notifikasi Telegram hanya dicatat dan tidak membatalkan backup.

## Persyaratan

| Komponen | Kebutuhan |
|---|---|
| Sistem | Linux, Bash 4+ |
| Utilitas host | GNU coreutils termasuk `timeout`, util-linux termasuk `flock`/`ionice`, curl, rclone, dan gzip atau zstd sesuai konfigurasi |
| Mode host | `mysqldump`, atau `pg_dump`/`pg_dumpall` |
| Mode Docker | Docker CLI; client database, `nice`, dan GNU `timeout` tersedia dalam container |
| Tes regresi | Python 3 standard library; tidak perlu paket pip tambahan |

Versi `pg_dump` harus sama atau lebih baru dari server PostgreSQL. Image MariaDB yang hanya menyediakan `mariadb-dump` belum didukung. Versi database selain yang tercantum pada hasil pengujian belum diverifikasi dalam pengujian ini.

## Panduan instalasi

Contoh perintah instalasi berikut dijalankan sebagai root pada Debian/Ubuntu. Jika memakai user lain, sesuaikan ownership folder dan log; konfigurasi rclone serta cron harus dijalankan oleh user yang sama.

### 1. Install dependency

```bash
apt update
apt install -y bash coreutils util-linux curl unzip gzip zstd
```

Jika zstd tidak tersedia, `COMPRESS=true` otomatis memakai gzip. Client database hanya perlu dipasang pada host untuk mode `host`:

```bash
apt install -y default-mysql-client postgresql-client
```

Versi `pg_dump` harus sama atau lebih baru dari server PostgreSQL. Jika perlu, gunakan repo PGDG: https://www.postgresql.org/download/linux/

Mode `docker` membutuhkan client database, `nice`, dan GNU `timeout` di dalam container. Periksa dependency tersebut pada image yang akan dipakai.

### 2. Install dan hubungkan rclone

Gunakan paket tepercaya dari distribusi atau unduh installer resmi dan periksa sebelum menjalankannya sebagai root:

```bash
curl -fsS https://rclone.org/install.sh -o /tmp/install-rclone.sh
less /tmp/install-rclone.sh
bash /tmp/install-rclone.sh
rclone version
rclone config
```

Buat remote dengan konfigurasi berikut:

| Pengaturan | Nilai |
|---|---|
| Nama remote | `gdrive` |
| Storage | `drive` |
| `client_id` / `client_secret` | OAuth client milik sendiri |
| Scope | `drive.file`, akses terbatas pada file yang dibuat aplikasi |
| Browser pada server headless | Pilih `n`; lakukan authorize di laptop |

Jangan mengandalkan client ID bersama. Panduan resmi membuat OAuth client: https://rclone.org/drive/#making-your-own-client-id

Pada server tanpa browser, jalankan perintah `rclone authorize` yang ditampilkan server di laptop yang memiliki browser dan rclone. Salin token hasilnya ke prompt konfigurasi server; jangan bagikan atau commit token tersebut.

```bash
rclone mkdir gdrive:backup-db
rclone lsd gdrive:
rclone config file
```

Lindungi file konfigurasi rclone dengan izin `600`. Dengan scope `drive.file`, folder yang dibuat manual lewat web mungkin tidak terlihat; biarkan rclone membuat folder agar tidak muncul duplikat.

Untuk data sensitif, gunakan remote `rclone crypt` di atas Drive dan arahkan `RCLONE_REMOTE` ke remote crypt tersebut. Simpan password/salt crypt serta prosedur pemulihan di tempat aman terpisah. Pastikan underlying remote tetap memakai Google Drive Trash.

### 3. Siapkan user database

Gunakan user backup khusus dengan hak minimum yang diperlukan. Contoh MySQL 8.0.20+:

```sql
CREATE USER 'backup'@'localhost' IDENTIFIED BY 'ganti-password-kuat';
GRANT SELECT, SHOW VIEW, TRIGGER, EVENT, LOCK TABLES ON *.* TO 'backup'@'localhost';
GRANT SHOW_ROUTINE ON *.* TO 'backup'@'localhost';
```

Sesuaikan host akun dengan asal koneksi; hindari `%` jika tidak perlu. Grant contoh ini luas karena mendukung routines, triggers, events, dan seluruh database; sesuaikan dengan kebutuhan dan versi server.

Untuk PostgreSQL satu database, gunakan role yang dapat membaca seluruh objek yang dibackup. `pg_dumpall` termasuk roles dan biasanya memerlukan superuser. Dump satu database tidak menyertakan definisi roles global.

Koneksi lintas mesin harus berada di jaringan tepercaya dengan perlindungan TLS sesuai konfigurasi client/server. Script tidak memaksakan TLS.

### 4. Pasang script

Dari folder repository:

```bash
umask 077
install -d -m 700 /opt/db-backup /var/backups/db
install -m 700 backup-db.sh /opt/db-backup/backup-db.sh
if [ ! -e /opt/db-backup/.env ]; then
    install -m 600 .env.example /opt/db-backup/.env
fi
nano /opt/db-backup/.env
```

Isi nama target dan kredensial sendiri, lalu hapus target contoh yang tidak digunakan. Jangan menimpa `.env` produksi dengan template. Gunakan folder backup khusus milik user cron tanpa symlink. Izin file lama sebelum perbaikan perlu diperiksa sendiri.

## Konfigurasi

### Target database

Format setiap baris:

```text
engine|mode|target|user|password|database
```

Contoh blok di `.env`, hanya memakai placeholder:

```bash
BACKUP_TARGETS='
mysql|host|127.0.0.1:3306|backup|ganti-password|app_db
postgres|docker|pg-prod|postgres|ganti-password|erp
'
```

Gunakan `database=all` untuk seluruh database. Jangan indentasi baris target; baris yang diawali `#` diabaikan. Nilai tidak boleh mengandung `|` atau newline, dan nama database tidak boleh mengandung `/`. `.env` adalah kode shell: single quote di password harus di-escape dengan benar.

| Variabel | Default / contoh | Fungsi |
|---|---|---|
| `LOCAL_DIR` | `/var/backups/db` | Folder lokal absolut khusus backup |
| `COMPRESS` | `true` | zstd/gzip; `false` untuk SQL mentah |
| `RCLONE_REMOTE` | `gdrive:backup-db` (contoh) | Remote tujuan; wajib dikonfigurasi |
| `RCLONE_BWLIMIT` | `0`; template memakai `5M` | Batas bandwidth upload |
| `RETENTION_DAYS` | `30` | Umur retensi dalam hari, bilangan bulat positif |
| `DUMP_TIMEOUT` | `7200` | Batas setiap dump dalam detik |
| `UPLOAD_TIMEOUT` | `14400` | Batas upload dan masing-masing operasi retensi dalam detik |
| `TELEGRAM_BOT_TOKEN`, `TELEGRAM_CHAT_ID` | Kosong | Keduanya terisi untuk mengaktifkan notifikasi |

## Uji manual, Telegram, dan cron

### Notifikasi Telegram

Buat bot melalui BotFather, lalu isi `TELEGRAM_BOT_TOKEN` dan `TELEGRAM_CHAT_ID` sendiri. Notifikasi aktif hanya jika keduanya terisi. Script mengirim status mulai, kegagalan, dan ringkasan durasi/target/upload/retensi.

Pesan error dapat berisi hostname, nama database, serta detail server; gunakan chat privat yang sesuai. Kegagalan HTTP Telegram dicatat dan tidak membatalkan backup; timeout setiap notifikasi 10 detik. Periksa pesan benar-benar diterima saat pengujian manual.

### Jalankan manual

Menjalankan script berikut benar-benar mencoba upload jika remote telah dikonfigurasi:

```bash
/opt/db-backup/backup-db.sh
echo "exit: $?"
```

Periksa hasil di Drive, file yang masih lokal, pesan Telegram, dan lakukan restore ke target terpisah:

```bash
rclone ls gdrive:backup-db
ls -la /var/backups/db
```

Retensi hanya menyentuh file dump berawalan hostname yang sama di folder tujuan teratas. File melebihi umur retensi dipindahkan ke Trash; Trash masih memakai kuota sampai dibersihkan. Perubahan hostname memerlukan pemeriksaan backup lama secara manual. Pantau disk lokal jika upload terus gagal.

### Pasang cron

Periksa timezone dengan `timedatectl`. Setelah pengujian manual selesai, contoh cron jam 01:00 pada server dengan timezone `Asia/Jakarta`:

```bash
touch /var/log/db-backup.log
chmod 600 /var/log/db-backup.log
crontab -e
```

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

## Restore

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

## Hasil pengujian

Pengujian ulang dilakukan pada **21 Desember 2026**, setelah perbaikan script. Database dummy memakai **PostgreSQL 17.12** dan **MySQL 8.4.13**.

### Backup–restore nyata: 8/8 lulus

Pengujian round-trip menggunakan fungsi dump/verifikasi dari script dan restore melalui client database nyata. Snapshot data dan schema fixture sebelum/sesudah restore dibandingkan; kontrol alur script diuji terpisah melalui tes regresi dan uji script utuh di Linux.

| Database | Cakupan | Format | Verifikasi | Snapshot setelah restore | Ukuran arsip (byte) |
|---|---|---|---|---|---:|
| PostgreSQL | Satu database | SQL | Lulus | Identik | 4.961 |
| PostgreSQL | Satu database | gzip | Lulus | Identik | 1.605 |
| PostgreSQL | Satu database | zstd | Lulus | Identik | 1.719 |
| PostgreSQL | Semua database | zstd | Lulus | Identik | 2.591 |
| MySQL | Satu database | SQL | Lulus | Identik | 9.298 |
| MySQL | Satu database | gzip | Lulus | Identik | 2.260 |
| MySQL | Satu database | zstd | Lulus | Identik | 2.563 |
| MySQL | Semua database | zstd | Lulus | Identik | 586.948 |

Ukuran di atas berasal dari fixture kecil, bukan benchmark performa atau estimasi ukuran database produksi. Format SQL/gzip untuk cakupan `all` tidak termasuk delapan skenario ini.

Pemeriksaan mencakup:

- Isi baris: Unicode, NULL vs string kosong, decimal, JSON, binary, dan timestamp.
- Schema fixture, views, ownership, triggers, foreign keys, dan CHECK constraints.
- Sequence/auto-increment: insert setelah restore menghasilkan ID berikutnya `4`.
- Trigger tetap bekerja; insert yang melanggar foreign key/CHECK ditolak.
- MySQL routines dan events ikut dipulihkan pada fixture.
- Dump `all`: database tambahan serta roles PostgreSQL/accounts MySQL yang diuji cocok dengan sumber.
- Hasil dekompresi identik byte-per-byte dengan SQL sebelum kompresi.

Verifier PostgreSQL kini menerima footer dump valid yang diikuti `\unrestrict`; kasus yang sebelumnya ditolak sudah lulus.

### Pengujian kegagalan dan keamanan

| Pengujian | Hasil |
|---|---|
| Arsip gzip/zstd terpotong | 6/6 ditolak verifier |
| Password MySQL salah | Ditolak dengan exit nonzero melalui pipeline `pipefail` |
| Tes regresi script | 15 tes: 14 lulus, 1 khusus izin POSIX dilewati di Windows |
| Script utuh di Linux | Backup PostgreSQL mode host lulus; rclone dimock dan Telegram dinonaktifkan |
| Izin file pada Linux | Folder `700`, dump `600`; UID `65534` tidak dapat membaca dump |
| Isolasi database dummy | Empat container memakai `--network none`, tanpa port yang dipublikasikan |
| Pembersihan pengujian | Container/volume dummy dihapus; container dan volume asli tidak berubah |

Tes regresi mencakup footer PostgreSQL, dump/rename/upload gagal, folder gagal disiapkan, konfigurasi kosong, mode/port tidak valid, target duplikat, path database tidak valid, field berlebih, dan cakupan retensi. Operasi Docker/rclone pada tes regresi dimock; hasil tersebut bukan bukti transfer atau retensi Google Drive nyata.

### Menjalankan tes regresi

Dari folder repository:

```bash
bash -n backup-db.sh
python3 -m unittest discover -s tests -v
```

Suite ini tidak mengakses database produksi, Google Drive, atau Telegram. Uji round-trip Docker menggunakan harness lokal terpisah; harness, kredensial dummy, dump, dan artefak hasil pengujian tidak dipublikasikan dalam repository ini.

## Keamanan dan batas penggunaan

- **Kompresi bukan enkripsi.** Untuk data sensitif gunakan `rclone crypt`, dan simpan kunci pemulihan di tempat aman terpisah.
- `.env` di-`source` sebagai kode shell. Batasi akses ke operator tepercaya; jangan commit `.env`, token, konfigurasi rclone, atau dump.
- Gunakan user database dengan hak minimum yang diperlukan. Akses Docker setara hak root; jangan memberikannya kepada user tidak tepercaya.
- Verifikasi footer/dekompresi bukan validasi penuh seluruh data atau perlindungan terhadap perubahan yang disengaja. Lakukan tes restore berkala.
- MySQL `--single-transaction` konsisten untuk tabel transaksional seperti InnoDB, bukan MyISAM; hindari DDL saat dump. Backup `all` tidak menjamin snapshot serentak lintas database.
- Dump satu database PostgreSQL tidak mencakup definisi roles global. Siapkan roles pemilik/grantee sebelum restore dan gunakan `psql -X -v ON_ERROR_STOP=1`.
- Restore PostgreSQL `all` sebaiknya ke cluster kosong dengan bootstrap superuser berbeda dari roles sumber agar tidak terjadi konflik role.
- Script tidak memaksakan TLS koneksi database. Gunakan jaringan tepercaya dan perlindungan TLS sesuai konfigurasi client/server.
- Timeout Docker membatasi proses dump di container, bukan Docker daemon yang macet. Jangan menjalankan salinan script berbeda dengan folder/remote yang sama.
- Trash Google Drive tetap memakai kuota. Pantau kuota remote dan disk lokal jika upload terus gagal.
- Notifikasi dapat berisi hostname, nama database, dan detail error server; pilih chat privat yang sesuai.

Hasil pengujian membuktikan skenario dummy yang disebutkan, bukan jaminan untuk seluruh versi, beban produksi, atau lingkungan deployment. **Upload/retensi Google Drive dan pengiriman Telegram tetap menjadi pengujian manual operator.**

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
