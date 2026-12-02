/* ================================================================
   SUPABASE DATABASE SETUP
   ================================================================
   1. Login ke https://supabase.com/dashboard
   2. Pilih project baru
   3. Buka tab "SQL Editor"
   4. Copy dan jalankan script di bawah ini
   5. Masukkan SUPABASE_CONFIG ke assets/js/supabase-config.js
   ================================================================ */

-- 0. HELPER WAKTU WIB (didefinisikan paling awal — dipakai tabel & fungsi).
-- Zona waktu database Supabase umumnya UTC — bukan WIB. Semua evaluasi
-- jadwal & tanggal HARUS memakai helper ini agar sesuai waktu Indonesia
-- (Asia/Jakarta) apa pun setting zona database-nya.
--   now_wib()        : timestamp WIB saat ini (tanpa zona)
--   now_wib()::date  : tanggal hari ini menurut WIB
--   now_wib()::time  : jam saat ini menurut WIB
create or replace function now_wib()
returns timestamp
language sql
stable
as $$
  select (now() at time zone 'Asia/Jakarta');
$$;

-- 1. Tabel sessions (setiap project punya 1 baris id=1)
create table if not exists sessions (
  id int primary key default 1 check (id = 1),
  manual_override text check (manual_override in ('AKTIF','NONAKTIF')) null,
  scheduled_starts_at time null,
  scheduled_ends_at time null,
  override_reason text default null,
  updated_at timestamptz default now()
);

-- Tambah kolom override_reason jika belum ada (untuk DB lama)
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'sessions' AND column_name = 'override_reason') THEN
    ALTER TABLE sessions ADD COLUMN override_reason text default null;
  END IF;
END
$$;

-- Sisipkan baris default kalau belum ada (dengan jadwal 06:00–07:00 otomatis)
insert into sessions (id, scheduled_starts_at, scheduled_ends_at)
values (1, '06:00:00', '07:00:00')
on conflict (id) do nothing;

-- 2. Fungsi untuk mendapatkan status session (sumber kebenaran server)
-- Perbaikan: jika schedule NULL, hasil FALSE (bukan NULL) agar konsisten di frontend
-- `override_reason` ikut dikirim agar bisa ditampilkan sebagai pesan custom
-- ketika admin menutup sesi (mis. "Absensi diliburkan karena kegiatan").
-- Jadwal (jam mulai/selesai) dievaluasi dalam WIB, bukan zona database (UTC).
create or replace function get_session_status()
returns jsonb
language sql
security definer
as $$
  select jsonb_build_object(
    'active',
    case
      when s.manual_override is not null then (s.manual_override = 'AKTIF')
      when s.scheduled_starts_at is null or s.scheduled_ends_at is null then false
      else (now_wib()::time >= s.scheduled_starts_at and now_wib()::time < s.scheduled_ends_at)
    end,
    'manual_override', s.manual_override,
    'override_reason', s.override_reason,
    'scheduled_starts_at', to_char(s.scheduled_starts_at, 'HH24:MI'),
    'scheduled_ends_at', to_char(s.scheduled_ends_at, 'HH24:MI'),
    'server_time', to_char(now_wib(), 'YYYY-MM-DD HH24:MI:SS')
  )
  from sessions s
  where s.id = 1
$$;

-- 3. Tabel students (identitas siswa — bisa diimport dari localStorage lama)
create table if not exists students (
  id bigint generated always as identity primary key,
  nis text not null unique,
  nama text not null,
  kelas text default '',
  jurusan text default '',
  jk text default 'L' check (jk in ('L','P')),
  created_at timestamptz default now()
);

-- Tambahkan kolom `aktif` pada students (untuk DB lama). Siswa nonaktif tidak
-- muncul di pencarian nama dan tidak boleh check-in.
alter table students add column if not exists aktif boolean not null default true;

-- 4. Tabel check_ins (rekam absensi server-validated)
-- checkin_date = tanggal menurut WIB (fungsi insert selalu mengisi eksplisit;
-- default diubah dari current_date ke now_wib() karena zona DB = UTC).
create table if not exists check_ins (
  id bigint generated always as identity primary key,
  student_id bigint references students(id) on delete cascade not null,
  checkin_date date default now_wib()::date not null,
  checked_in_at timestamptz default now() not null,
  selfie_path text default null,
  location_lat double precision default null,
  location_lng double precision default null,
  location_accuracy real default null,
  location_within_radius boolean default null,
  location_state text default null,
  location_reason text default null,
  unique (student_id, checkin_date)
);
-- Perbaiki default untuk tabel yang sudah ada (dari current_date/UTC ke WIB)
do $$
begin
  if exists (select 1 from information_schema.columns
             where table_name = 'check_ins' and column_name = 'checkin_date'
               and column_default like '%current_date%') then
    alter table check_ins alter column checkin_date set default now_wib()::date;
  end if;
end
$$;

-- 5. Index untuk performa query check-in harian
create index if not exists idx_checkins_date on check_ins(checkin_date);
create index if not exists idx_checkins_student on check_ins(student_id);

-- 5b. Dukungan INPUT MANUAL (siswa mengetik nama & kelas sendiri).
-- `student_id` dibuat nullable agar check-in bisa disimpan walau siswa belum
-- terdaftar di tabel students. Nama & kelas asli dari siswa disimpan di kolom
-- `nama_manual` / `kelas_manual`.
alter table check_ins alter column student_id drop not null;
alter table check_ins add column if not exists nama_manual text;
alter table check_ins add column if not exists kelas_manual text;

-- 5c. Tabel penampung data siswa yang diketik manual, menunggu ditinjau admin.
-- Setelah disetujui admin, barisnya dipindahkan ke tabel `students`.
create table if not exists pending_students (
  id bigint generated always as identity primary key,
  nama text not null,
  kelas text not null,
  checkin_id bigint references check_ins(id) on delete set null,
  selfie_path text default null,
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  created_at timestamptz default now(),
  reviewed_at timestamptz default null
);

create index if not exists idx_pending_status on pending_students(status);
create index if not exists idx_pending_created on pending_students(created_at);

-- 6. Bucket Storage untuk selfie (PRIVAT — tidak publik)
-- Selfie hanya boleh diakses admin via signed URL, bukan anon/public.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('selfies', 'selfies', false, 2097152, array['image/jpeg','image/png'])
on conflict (id) do nothing;

/*
  KEBIJAKAN STORAGE (bucket `selfies`)

  Yang dibutuhkan agar alur bekerja:
    - UPLOAD (INSERT) : siswa upload selfie        -> butuh policy INSERT
    - SIGN (SELECT)   : admin membuat signed URL   -> butuh policy SELECT
      (Signed URL dibuat Supabase dari baris di storage.objects, jadi tanpa
       policy SELECT, endpoint sign akan menjawab "Object not found".)

  CATATAN PRIVASI PENTING:
    Dengan policy SELECT di bawah, siapa pun yang memiliki anon key secara
    TEKNIS dapat membuat signed URL bila ia tahu path file. Ini konsekuensi
    dari arsitektur "anon key di frontend + dashboard tanpa login".
    Mitigasi yang dipakai:
      - Bucket tetap privat (public=false), jadi tanpa signed URL file tidak
        bisa diakses langsung.
      - URL yang dihasilkan berumur pendek (60 detik).
      - Path file memakai tanggal + id + jam + random, sulit ditebak.
    Untuk keamanan penuh, tambahkan Supabase Auth pada dashboard admin lalu
    batasi policy SELECT hanya untuk user yang login (lihat komentar di bawah).
*/

-- Bersihkan policy lama
drop policy if exists "Selfie read anon" on storage.objects;

-- Upload: anon boleh INSERT ke bucket selfies
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE policyname = 'Selfie upload anon' AND schemaname = 'storage' AND tablename = 'objects') THEN
    CREATE POLICY "Selfie upload anon" ON storage.objects
      FOR INSERT TO anon, authenticated
      WITH CHECK (bucket_id = 'selfies');
  END IF;
END
$$;

-- Baca/sign: izinkan SELECT pada bucket selfies agar signed URL bisa dibuat.
-- (Tanpa ini, upload sukses tapi file "tidak ditemukan" saat di-sign.)
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE policyname = 'Selfie sign selfies' AND schemaname = 'storage' AND tablename = 'objects') THEN
    CREATE POLICY "Selfie sign selfies" ON storage.objects
      FOR SELECT TO anon, authenticated
      USING (bucket_id = 'selfies');
  END IF;
END
$$;

-- Hapus: izinkan admin menghapus selfie (mis. pembersihan berkala)
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE policyname = 'Selfie delete selfies' AND schemaname = 'storage' AND tablename = 'objects') THEN
    CREATE POLICY "Selfie delete selfies" ON storage.objects
      FOR DELETE TO anon, authenticated
      USING (bucket_id = 'selfies');
  END IF;
END
$$;


/* ================================================================
   8. FUNGSI CHECK-IN TANPA NIS (revisi alur absensi)
   ================================================================
   Identitas yang dipakai hanya: nama, kelas, selfie, timestamp server.
   Frontend TIDAK pernah menerima / mengirim NIS.
   ================================================================ */

-- 8a. Cari siswa berdasarkan NAMA (case-insensitive), hanya yang aktif.
-- Mengembalikan id, nama, kelas — tanpa NIS.
create or replace function find_students(p_q text)
returns table (id bigint, nama text, kelas text)
language sql
security definer
as $$
  select s.id, s.nama, coalesce(s.kelas, '') as kelas
  from students s
  where s.aktif = true
    and (p_q is null or trim(p_q) = '' or s.nama ilike '%' || trim(p_q) || '%')
  order by s.nama asc
  limit 25;
$$;

-- 8b. Ambil identitas publik siswa (nama + kelas) berdasarkan id internal.
-- Dipakai untuk menampilkan kelas otomatis setelah nama dipilih.
create or replace function get_student_public(p_id bigint)
returns jsonb
language sql
security definer
as $$
  select jsonb_build_object(
    'id', s.id,
    'nama', s.nama,
    'kelas', coalesce(s.kelas, '')
  )
  from students s
  where s.id = p_id and s.aktif = true;
$$;

-- 8c. Simpan check-in (server-validated).
-- - Sesi harus AKTIF (memakai get_session_status())
-- - Siswa harus ada & aktif
-- - checkin_date & checked_in_at memakai WAKTU SERVER (bukan jam device siswa)
-- - Satu siswa hanya boleh 1 check-in valid per hari (unique constraint)
create or replace function submit_checkin(p_student_id bigint, p_selfie_path text default null)
returns jsonb
language plpgsql
security definer
as $$
declare
  v_status jsonb;
  v_student students;
  v_row check_ins;
begin
  -- 1. Sesi harus aktif
  v_status := get_session_status();
  if (v_status ->> 'active')::boolean is not true then
    return jsonb_build_object('error', 'ABSENSI_TIDAK_AKTIF');
  end if;

  -- 2. Siswa harus ada & aktif
  select * into v_student from students where id = p_student_id and aktif = true;
  if not found then
    return jsonb_build_object('error', 'SISWA_TIDAK_DITEMUKAN');
  end if;

  -- 3. Anti-duplikat: sudah check-in hari ini? (tanggal WIB)
  if exists (select 1 from check_ins c where c.student_id = p_student_id and c.checkin_date = now_wib()::date) then
    return jsonb_build_object('error', 'SUDAH_CHECKIN_HARI_INI');
  end if;

  -- 4. Simpan dengan tanggal & jam SERVER (tanggal dievaluasi WIB)
  begin
    insert into check_ins (student_id, checkin_date, checked_in_at, selfie_path)
    values (p_student_id, now_wib()::date, now(), p_selfie_path)
    returning * into v_row;
  exception when unique_violation then
    -- Balapan dua permintaan bersamaan
    return jsonb_build_object('error', 'SUDAH_CHECKIN_HARI_INI');
  end;

  return jsonb_build_object(
    'success', true,
    'checkin_id', v_row.id,
    'timestamp', v_row.checked_in_at,
    'nama', v_student.nama,
    'kelas', coalesce(v_student.kelas, ''),
    'selfie_path', v_row.selfie_path
  );
end;
$$;

-- 8d. Tanggal server hari ini — selalu WIB (Asia/Jakarta), apa pun zona DB.
-- Dipakai dashboard & klien agar tidak bergantung jam device siswa.
create or replace function get_server_date()
returns text
language sql
security definer
as $$
  select to_char(now_wib()::date, 'YYYY-MM-DD');
$$;

-- 8e. (DIHAPUS) get_selfie_url()
-- Signed URL TIDAK dibuat dari SQL: tidak ada fungsi storage.create_signed_url.
-- Signed URL dibuat lewat Storage REST API (dipakai supabase-js createSignedUrl
-- di assets/js/supabase-client.js -> getSelfieUrl()).
-- Yang dibutuhkan hanyalah policy SELECT pada storage.objects (sudah dibuat di
-- bagian 6). Fungsi SQL ini sengaja di-drop bila sebelumnya pernah dibuat.
drop function if exists get_selfie_url(text, int);

/* ================================================================
   10. CHECK-IN DENGAN INPUT MANUAL (nama + kelas diketik siswa)
   ================================================================
   Siswa tidak lagi memilih dari daftar. Ia mengetik NAMA dan KELAS sendiri.
   Data disimpan di check_ins (nama_manual/kelas_manual) DAN dicatat di
   pending_students untuk ditinjau admin.
   ================================================================ */

-- 10a. Simpan check-in manual (server-validated).
-- - Sesi harus AKTIF
-- - Nama & kelas wajib (setelah dipangkas spasi)
-- - Siswa terdaftar (nama+kelas cocok, aktif) tetap ditautkan ke check_ins,
--   TETAPI tetap masuk pending dan belum dapat poin sampai admin menyetujui.
-- - Nama baru juga masuk pending_students untuk ditinjau admin
-- - Anti-duplikat: nama+kelas sama ATAU student_id sama pada hari yang sama
-- - Tanggal & jam memakai WAKTU SERVER
create or replace function submit_checkin_manual(
  p_nama text,
  p_kelas text,
  p_selfie_path text default null
)
returns jsonb
language plpgsql
security definer
as $$
declare
  v_status jsonb;
  v_nama text;
  v_kelas text;
  v_row check_ins;
  v_pending_id bigint;
  v_student_id bigint;
  v_morning jsonb;
begin
  -- 1. Sesi harus aktif
  v_status := get_session_status();
  if (v_status ->> 'active')::boolean is not true then
    return jsonb_build_object('error', 'ABSENSI_TIDAK_AKTIF');
  end if;

  -- 2. Bersihkan & validasi input
  v_nama := regexp_replace(coalesce(trim(p_nama), ''), '\s+', ' ', 'g');
  v_kelas := regexp_replace(coalesce(trim(p_kelas), ''), '\s+', ' ', 'g');

  if length(v_nama) < 3 then
    return jsonb_build_object('error', 'NAMA_TIDAK_VALID');
  end if;
  if length(v_nama) > 80 then
    return jsonb_build_object('error', 'NAMA_TERLALU_PANJANG');
  end if;
  if length(v_kelas) < 1 then
    return jsonb_build_object('error', 'KELAS_TIDAK_VALID');
  end if;
  if length(v_kelas) > 40 then
    return jsonb_build_object('error', 'KELAS_TERLALU_PANJANG');
  end if;

  -- 3. Cari siswa aktif dengan nama & kelas yang cocok.
  --    Jika ketemu: check-in tetap ditautkan ke siswa untuk proteksi duplikat,
  --    tetapi poin TIDAK diberikan sampai admin menyetujui pending.
  --    Jika tidak: check-in tetap masuk pending sebagai siswa baru.
  select s.id into v_student_id
  from students s
  where s.aktif = true
    and lower(trim(s.nama)) = lower(v_nama)
    and lower(trim(coalesce(s.kelas, ''))) = lower(v_kelas)
  order by s.id
  limit 1;

  -- 4a. Anti-duplikat nama + kelas sama hari ini (untuk semua, termasuk pending)
  if exists (
    select 1 from check_ins c
    where c.checkin_date = now_wib()::date
      and lower(trim(coalesce(c.nama_manual, ''))) = lower(v_nama)
      and lower(trim(coalesce(c.kelas_manual, ''))) = lower(v_kelas)
  ) then
    return jsonb_build_object('error', 'SUDAH_CHECKIN_HARI_INI');
  end if;

  -- 4b. Anti-duplikat berdasarkan student_id (mencegah bentrok unique
  --     bila nama/kelas diketik sedikit berbeda dari data master).
  if v_student_id is not null and exists (
    select 1 from check_ins c
    where c.student_id = v_student_id
      and c.checkin_date = now_wib()::date
  ) then
    return jsonb_build_object('error', 'SUDAH_CHECKIN_HARI_INI');
  end if;

  -- 5. Simpan check-in (tanggal dievaluasi WIB; checked_in_at tetap timestamp absolut)
  insert into check_ins (student_id, checkin_date, checked_in_at, selfie_path, nama_manual, kelas_manual)
  values (v_student_id, now_wib()::date, now(), p_selfie_path, v_nama, v_kelas)
  returning * into v_row;

  -- 6. SEMUA check-in masuk pending. Siswa terdaftar tetap ditautkan ke
  --    student_id agar unique (student_id, checkin_date) mencegah scan ganda,
  --    tetapi poin baru dicatat setelah admin menyetujui.
  insert into pending_students (nama, kelas, checkin_id, selfie_path, status)
  values (v_nama, v_kelas, v_row.id, p_selfie_path, 'pending')
  returning id into v_pending_id;

  v_morning := jsonb_build_object('status', 'menunggu_approval');

  return jsonb_build_object(
    'success', true,
    'checkin_id', v_row.id,
    'pending_id', v_pending_id,
    'student_id', v_student_id,
    'timestamp', v_row.checked_in_at,
    'nama', v_nama,
    'kelas', v_kelas,
    'selfie_path', v_row.selfie_path,
    'morning', v_morning
  );
end;
$$;

-- 10b. Daftar semua check-in yang menunggu ditinjau admin.
-- Termasuk siswa terdaftar yang belum di-approve dan nama baru.
create or replace function list_pending_students(p_status text default 'pending')
returns table (
  id bigint,
  nama text,
  kelas text,
  status text,
  selfie_path text,
  created_at timestamptz
)
language sql
security definer
as $$
  select p.id, p.nama, p.kelas, p.status, p.selfie_path, p.created_at
  from pending_students p
  where p.status = coalesce(nullif(trim(p_status), ''), 'pending')
  order by p.created_at desc
  limit 500;
$$;

-- 10c. Setujui data pending -> tautkan/buat siswa, lalu catat poin.
-- Untuk siswa yang sudah terdaftar, pakai student_id dari check_ins agar
-- tidak salah mencocokkan nama/kelas yang mirip.
-- Kolom `nis` wajib & unik, jadi siswa baru diisi otomatis dengan 'AUTO-<id>'
-- (tidak dipakai aplikasi maupun ditampilkan ke siswa).
create or replace function approve_pending_student(p_id bigint)
returns jsonb
language plpgsql
security definer
as $$
declare
  v_row pending_students;
  v_nis text;
  v_student_id bigint;
  v_morning jsonb;
begin
  select * into v_row from pending_students where id = p_id;
  if not found then
    return jsonb_build_object('error', 'PENDING_TIDAK_DITEMUKAN');
  end if;
  if v_row.status <> 'pending' then
    return jsonb_build_object('error', 'SUDAH_DITINJAU', 'status', v_row.status);
  end if;

  -- Prioritaskan siswa yang sudah tertaut di check-in (siswa terdaftar).
  if v_row.checkin_id is not null then
    select c.student_id into v_student_id
    from check_ins c
    where c.id = v_row.checkin_id;
  end if;

  -- Kalau belum tertaut, cari siswa dengan nama & kelas sama (hindari duplikat).
  if v_student_id is null then
    select s.id into v_student_id
    from students s
    where lower(trim(s.nama)) = lower(trim(v_row.nama))
      and lower(trim(coalesce(s.kelas, ''))) = lower(trim(v_row.kelas))
    limit 1;
  end if;

  if v_student_id is null then
    v_nis := 'AUTO-' || p_id::text;
    insert into students (nis, nama, kelas, aktif)
    values (v_nis, v_row.nama, v_row.kelas, true)
    on conflict (nis) do nothing
    returning id into v_student_id;

    -- Kalau bentrok nis (sudah ada), ambil baris yang ada
    if v_student_id is null then
      select s.id into v_student_id from students s where s.nis = v_nis;
    end if;
  end if;

  -- Tautkan check-in ke siswa (jika belum tertaut).
  if v_row.checkin_id is not null and v_student_id is not null then
    update check_ins set student_id = v_student_id where id = v_row.checkin_id;
  end if;

  update pending_students
  set status = 'approved', reviewed_at = now()
  where id = p_id;

  -- Catat ke apresiasi "Berangkat Pagi" SETELAH disetujui.
  -- (Fungsi sync_morning_from_checkin dibuat di bagian 12.)
  if v_row.checkin_id is not null then
    v_morning := sync_morning_from_checkin(v_row.checkin_id);
  end if;

  return jsonb_build_object(
    'success', true,
    'student_id', v_student_id,
    'morning', v_morning
  );
end;
$$;

-- 10d. Abaikan data pending (tidak dimasukkan ke students).
create or replace function reject_pending_student(p_id bigint)
returns jsonb
language plpgsql
security definer
as $$
begin
  update pending_students
  set status = 'rejected', reviewed_at = now()
  where id = p_id and status = 'pending';

  if not found then
    return jsonb_build_object('error', 'TIDAK_BISA_DIABAIKAN');
  end if;
  return jsonb_build_object('success', true);
end;
$$;

-- 10e. Daftar check-in hari ini (mendukung siswa manual & terdaftar).
-- Untuk siswa terdaftar -> pakai nama/kelas dari tabel students.
-- Untuk siswa manual    -> pakai nama_manual/kelas_manual.
-- `student_id` dipakai dashboard untuk mencocokkan status poin dari
-- list_morning_records().
-- `is_pending` = ada pending_students berstatus 'pending' untuk check-in ini.
-- Ini mencakup siswa terdaftar yang belum di-approve.
-- Jangan join ke morning_records di sini karena fungsi ini didefinisikan
-- sebelum tabel morning_records dibuat.
drop function if exists list_today_checkins();

create or replace function list_today_checkins()
returns table (
  id bigint,
  student_id bigint,
  nama text,
  kelas text,
  checked_in_at timestamptz,
  selfie_path text,
  is_pending boolean
)
language sql
security definer
as $$
  select
    c.id,
    c.student_id,
    coalesce(s.nama, c.nama_manual, '(tanpa nama)') as nama,
    coalesce(s.kelas, c.kelas_manual, '') as kelas,
    c.checked_in_at,
    c.selfie_path,
    exists (
      select 1 from pending_students p
      where p.checkin_id = c.id and p.status = 'pending'
    ) as is_pending
  from check_ins c
  left join students s on s.id = c.student_id
  where c.checkin_date = now_wib()::date
  order by c.checked_in_at asc;
$$;

/* ================================================================
   11. HAPUS RIWAYAT (khusus admin)
   ================================================================
   Menghapus riwayat check-in (bukan hari ini) + data pending yang sudah
   ditinjau. File selfie di Storage dihapus terpisah oleh klien memakai
   daftar path dari collect_selfie_paths().
   ================================================================ */

-- 11a. Kumpulkan path selfie yang akan ikut terhapus (dipanggil SEBELUM hapus).
-- p_mode:
--   'before' -> check-in sebelum p_before_date
--   'today'  -> check-in hari ini saja
--   'all_before' -> semua check-in sebelum hari ini (riwayat lama)
--   'all'    -> SEMUA check-in (termasuk hari ini)
create or replace function collect_selfie_paths(p_mode text, p_before_date date default null)
returns table (selfie_path text)
language sql
security definer
as $$
  select c.selfie_path
  from check_ins c
  where c.selfie_path is not null
    and (
      (p_mode = 'before' and p_before_date is not null and c.checkin_date < p_before_date)
      or (p_mode = 'today' and c.checkin_date = now_wib()::date)
      or (p_mode = 'all_before' and c.checkin_date < now_wib()::date)
      or (p_mode = 'all')
    );
$$;

-- 11b. Hitung berapa data yang akan terhapus (untuk konfirmasi admin).
create or replace function count_history_to_delete(p_mode text, p_before_date date default null)
returns jsonb
language sql
security definer
as $$
  select jsonb_build_object(
    'checkins', (
      select count(*) from check_ins c
      where
        (p_mode = 'before' and p_before_date is not null and c.checkin_date < p_before_date)
        or (p_mode = 'today' and c.checkin_date = now_wib()::date)
        or (p_mode = 'all_before' and c.checkin_date < now_wib()::date)
        or (p_mode = 'all')
    ),
    'pending', (
      select count(*) from pending_students p
      where p.status in ('approved', 'rejected')
        and (
          (p_mode = 'before' and p_before_date is not null and (p.created_at at time zone 'Asia/Jakarta')::date < p_before_date)
          or (p_mode = 'today' and (p.created_at at time zone 'Asia/Jakarta')::date = now_wib()::date)
          or p_mode in ('all_before', 'all')
        )
    )
  );
$$;

-- 11c. Hapus riwayat + data pending yang sudah ditinjau.
-- p_mode:
--   'before' -> sebelum p_before_date
--   'today'  -> hari ini saja
--   'all_before' -> semua sebelum hari ini
--   'all'    -> SEMUA (termasuk hari ini)
create or replace function delete_checkin_history(p_mode text, p_before_date date default null)
returns jsonb
language plpgsql
security definer
as $$
declare
  v_checkins int := 0;
  v_pending int := 0;
begin
  if p_mode not in ('before', 'today', 'all_before', 'all') then
    return jsonb_build_object('error', 'MODE_TIDAK_VALID');
  end if;
  if p_mode = 'before' and p_before_date is null then
    return jsonb_build_object('error', 'TANGGAL_WAJIB_DIISI');
  end if;

  -- Hapus pending yang sudah ditinjau
  delete from pending_students p
  where p.status in ('approved', 'rejected')
    and (
      (p_mode = 'before' and p_before_date is not null and (p.created_at at time zone 'Asia/Jakarta')::date < p_before_date)
      or (p_mode = 'today' and (p.created_at at time zone 'Asia/Jakarta')::date = now_wib()::date)
      or p_mode in ('all_before', 'all')
    );
  get diagnostics v_pending = row_count;

  -- Hapus check-in
  delete from check_ins c
  where
    (p_mode = 'before' and p_before_date is not null and c.checkin_date < p_before_date)
    or (p_mode = 'today' and c.checkin_date = now_wib()::date)
    or (p_mode = 'all_before' and c.checkin_date < now_wib()::date)
    or (p_mode = 'all');
  get diagnostics v_checkins = row_count;

  return jsonb_build_object(
    'success', true,
    'checkins_deleted', v_checkins,
    'pending_deleted', v_pending
  );
end;
$$;

/* ================================================================
   12. APRESIASI SISWA BERANGKAT PAGI (Supabase)
   ================================================================
   Menggantikan penyimpanan localStorage pada halaman berangkat-pagi.
   Data tersimpan di server sehingga bisa dibuka dari perangkat mana pun
   dan tidak hilang bila cache browser dibersihkan.

   Aturan: setiap check-in selama sesi QR aktif = 1 catatan = 1 poin.
   Banyak siswa boleh tercatat pada tanggal yang sama; 1 siswa maksimal 1x
   per tanggal. Semua check-in sebelum jam tutup sesi diperlakukan sama.
   ================================================================ */

-- 12a. Riwayat berangkat pagi per hari (banyak siswa per tanggal;
--      1 siswa hanya 1x per tanggal).
create table if not exists morning_records (
  id bigint generated always as identity primary key,
  student_id bigint references students(id) on delete cascade not null,
  tanggal date not null,
  nama text default '',
  kelas text default '',
  recorded_at timestamptz default now(),
  source text default 'checkin' check (source in ('checkin','manual')),
  unique (student_id, tanggal)
);

-- `checkin_at` = jam SERVER saat siswa mendaftar (dari check_ins.checked_in_at).
-- Tampil di halaman apresiasi sebagai "jam daftar" (jam:menit:detik WIB).
-- Null bila tidak ada check-in terkait (mis. catatan manual murni) —
-- tampilan memakai fallback `recorded_at` (jam saat admin mencatat).
alter table morning_records add column if not exists checkin_at timestamptz;

-- Isi ulang data lama: ambil jam check-in TERAWAL siswa pada tanggal yang sama.
-- Idempotent — hanya menimpa baris yang checkin_at-nya masih NULL.
update morning_records m
set checkin_at = sub.jam
from (
  select c.student_id, c.checkin_date, min(c.checked_in_at) as jam
  from check_ins c
  group by c.student_id, c.checkin_date
) sub
where m.student_id = sub.student_id
  and m.tanggal = sub.checkin_date
  and m.checkin_at is null;

create index if not exists idx_morning_tanggal on morning_records(tanggal);
create index if not exists idx_morning_student on morning_records(student_id);

-- 12b. Cache poin di tabel students (agar tampilan papan peringkat cepat).
-- Ditambah kolom `telp` & `alamat` (jurusan/jk sudah ada dari awal) supaya
-- form "Data Siswa" di halaman apresiasi tersimpan lengkap di server.
alter table students add column if not exists poin_apresiasi int not null default 0;
alter table students add column if not exists telp text default '';
alter table students add column if not exists alamat text default '';

-- 12c. Hitung ulang poin seorang siswa dari morning_records.
-- Rumus: 1 catatan berangkat pagi = 1 poin. Tidak ada sisa.
create or replace function hitung_poin_siswa(p_student_id bigint)
returns jsonb
language plpgsql
security definer
as $$
declare
  v_total int;
  v_poin int;
begin
  select count(*) into v_total from morning_records where student_id = p_student_id;
  v_poin := v_total;

  update students set poin_apresiasi = v_poin where id = p_student_id;

  return jsonb_build_object(
    'student_id', p_student_id,
    'total_pagi', v_total,
    'poin', v_poin,
    'sisa', 0
  );
end;
$$;

-- 12d. Catat "Berangkat Pagi" untuk check-in yang sudah disetujui admin.
-- Dipanggil oleh approve_pending_student(). Semua check-in selama sesi aktif
-- dicatat (bukan hanya yang terawal).
-- Return: { status: 'tercatat'|'sudah_ada'|'tidak_ada', ... }
create or replace function sync_morning_from_checkin(p_checkin_id bigint)
returns jsonb
language plpgsql
security definer
as $$
declare
  v_ci check_ins;
  v_nama text;
  v_kelas text;
begin
  -- Ambil data check-in
  select * into v_ci from check_ins where id = p_checkin_id;
  if not found then
    return jsonb_build_object('status', 'tidak_ada');
  end if;
  if v_ci.student_id is null then
    return jsonb_build_object('status', 'tidak_ada', 'alasan', 'checkin belum ditautkan ke siswa');
  end if;

  -- Sudah tercatat untuk tanggal itu?
  if exists (select 1 from morning_records m
             where m.student_id = v_ci.student_id and m.tanggal = v_ci.checkin_date) then
    return jsonb_build_object('status', 'sudah_ada');
  end if;

  -- Ambil nama & kelas dari master siswa
  select s.nama, coalesce(s.kelas, '') into v_nama, v_kelas
  from students s where s.id = v_ci.student_id;

  insert into morning_records (student_id, tanggal, nama, kelas, source, checkin_at)
  values (v_ci.student_id, v_ci.checkin_date, coalesce(v_nama, ''), coalesce(v_kelas, ''), 'checkin', v_ci.checked_in_at)
  on conflict (student_id, tanggal) do nothing;

  return jsonb_build_object(
    'status', 'tercatat',
    'student_id', v_ci.student_id,
    'tanggal', v_ci.checkin_date,
    'jam_daftar', v_ci.checked_in_at,
    'ringkasan', hitung_poin_siswa(v_ci.student_id)
  );
end;
$$;

-- 12e. Daftar siswa + total pagi + poin (untuk halaman apresiasi).
-- 1 catatan berangkat pagi = 1 poin. `sisa` selalu 0 (dipertahankan agar
-- bentuk respons lama tetap kompatibel dengan frontend).
-- NOTE: drop dulu bila versi lama ada — CREATE OR REPLACE tidak boleh
-- mengubah tipe return (versi lama hanya 7 kolom, tanpa jurusan/jk/telp/alamat).
drop function if exists list_apresiasi_siswa();
create or replace function list_apresiasi_siswa()
returns table (
  id bigint,
  nama text,
  kelas text,
  nis text,
  jurusan text,
  jk text,
  telp text,
  alamat text,
  total_pagi bigint,
  poin bigint,
  sisa bigint
)
language sql
security definer
as $$
  select
    s.id,
    s.nama,
    coalesce(s.kelas, '') as kelas,
    coalesce(s.nis, '') as nis,
    coalesce(s.jurusan, '') as jurusan,
    coalesce(s.jk, 'L') as jk,
    coalesce(s.telp, '') as telp,
    coalesce(s.alamat, '') as alamat,
    count(m.id)::bigint as total_pagi,
    count(m.id)::bigint as poin,
    0::bigint as sisa
  from students s
  left join morning_records m on m.student_id = s.id
  group by s.id, s.nama, s.kelas, s.nis, s.jurusan, s.jk, s.telp, s.alamat
  order by count(m.id) desc, s.nama asc;
$$;

-- 12f. Riwayat catatan berangkat pagi (untuk tampilan per tanggal / rekap).
-- `source` membedakan catatan otomatis dari check-in vs manual (koreksi admin).
-- NOTE: drop dulu bila versi lama ada — CREATE OR REPLACE tidak boleh
-- mengubah tipe return (baris OUT lama tanpa kolom `checkin_at`/`source`).
drop function if exists list_morning_records(date, date);
create or replace function list_morning_records(p_dari date default null, p_sampai date default null)
returns table (
  id bigint,
  student_id bigint,
  tanggal date,
  nama text,
  kelas text,
  recorded_at timestamptz,
  checkin_at timestamptz,
  source text
)
language sql
security definer
as $$
  select
    m.id, m.student_id, m.tanggal, m.nama, m.kelas,
    m.recorded_at, m.checkin_at, m.source
  from morning_records m
  where (p_dari is null or m.tanggal >= p_dari)
    and (p_sampai is null or m.tanggal <= p_sampai)
  order by m.tanggal desc, m.checkin_at asc nulls last, m.recorded_at asc;
$$;

-- 12g. Catat berangkat pagi secara manual (untuk data lama / koreksi admin).
-- p_identitas boleh berupa id siswa (angka) atau NAMA siswa.
-- checkin_at diisi OTOMATIS bila siswa punya check-in pada tanggal itu
-- (jam daftar sebenarnya); bila tidak ada, dibiarkan null dan tampilan
-- memakai fallback recorded_at (jam saat admin mencatat).
create or replace function tambah_morning_manual(p_identitas text, p_tanggal date)
returns jsonb
language plpgsql
security definer
as $$
declare
  v_student students;
  v_id bigint;
  v_checkin_at timestamptz;
begin
  if p_tanggal is null then
    return jsonb_build_object('error', 'TANGGAL_WAJIB_DIISI');
  end if;

  -- Coba sebagai id numerik dulu
  begin
    v_id := p_identitas::bigint;
  exception when others then
    v_id := null;
  end;

  if v_id is not null then
    select * into v_student from students where id = v_id;
  end if;

  if v_student.id is null then
    select * into v_student
    from students
    where lower(trim(nama)) = lower(trim(coalesce(p_identitas, '')))
    limit 1;
  end if;

  if v_student.id is null then
    return jsonb_build_object('error', 'SISWA_TIDAK_DITEMUKAN');
  end if;

  -- Jam daftar dari check-in siswa pada tanggal tsb (bila ada)
  select min(c.checked_in_at) into v_checkin_at
  from check_ins c
  where c.student_id = v_student.id and c.checkin_date = p_tanggal;

  insert into morning_records (student_id, tanggal, nama, kelas, source, checkin_at)
  values (v_student.id, p_tanggal, v_student.nama, coalesce(v_student.kelas, ''), 'manual', v_checkin_at)
  on conflict (student_id, tanggal) do nothing;

  return jsonb_build_object(
    'success', true,
    'student_id', v_student.id,
    'nama', v_student.nama,
    'jam_daftar', v_checkin_at,
    'ringkasan', hitung_poin_siswa(v_student.id)
  );
end;
$$;

-- 12h. Batalkan catatan berangkat pagi (koreksi admin).
create or replace function hapus_morning_record(p_student_id bigint, p_tanggal date)
returns jsonb
language plpgsql
security definer
as $$
begin
  delete from morning_records
  where student_id = p_student_id and tanggal = p_tanggal;

  if not found then
    return jsonb_build_object('error', 'CATATAN_TIDAK_DITEMUKAN');
  end if;

  return jsonb_build_object(
    'success', true,
    'ringkasan', hitung_poin_siswa(p_student_id)
  );
end;
$$;

-- 12i. Reset SELURUH catatan berangkat pagi sekaligus (menggantikan hapus satu-per-satu
-- dari browser). Cache poin semua siswa ikut dinolkan dalam satu transaksi.
create or replace function reset_morning_all()
returns jsonb
language plpgsql
security definer
as $$
declare
  v_terhapus int;
begin
  delete from morning_records;
  get diagnostics v_terhapus = row_count;

  update students set poin_apresiasi = 0;

  return jsonb_build_object(
    'success', true,
    'terhapus', v_terhapus
  );
end;
$$;

/* ================================================================
   12j. KOREKSI DATA LAMA: tanggal yang tergeser karena zona UTC.
   ================================================================
   Sebelum fungsi now_wib() ada, checkin_date dievaluasi memakai zona
   database (UTC) — siswa yang check-in pagi (sebelum 07:00 WIB) tercatat
   dengan tanggal KEMARIN. Blok ini menggeser tanggal ke kalender WIB:
     check_ins.checkin_date   <- (checked_in_at at 'Asia/Jakarta')::date
     morning_records.tanggal  <- (checkin_at   at 'Asia/Jakarta')::date
                               (hanya bila checkin_at terisi)
   Idempotent. Bila pergeseran membuat baris bertabrakan pada constraint
   unik, baris dengan id lebih besar dihapus (sisakan satu per hari).
   Cache poin semua siswa dihitung ulang setelahnya.
   ================================================================ */

-- 1) check_ins: hapus duplikat hari-WIB (id lebih besar kalah).
--    Untuk siswa terdaftar (student_id terisi) cukup pakai student_id;
--    untuk check-in manual (student_id NULL) pakai nama+kelas ternormalisasi
--    agar tidak salah menghapus siswa berbeda.
delete from check_ins c
using check_ins x
where (c.checked_in_at at time zone 'Asia/Jakarta')::date
    = (x.checked_in_at at time zone 'Asia/Jakarta')::date
  and x.id < c.id
  and (
    (c.student_id is not null and c.student_id = x.student_id)
    or (
      c.student_id is null and x.student_id is null
      and coalesce(c.nama_manual, '') <> ''
      and lower(trim(coalesce(c.nama_manual, '')))  = lower(trim(coalesce(x.nama_manual, '')))
      and lower(trim(coalesce(c.kelas_manual, ''))) = lower(trim(coalesce(x.kelas_manual, '')))
    )
  );

-- 2) Geser checkin_date ke tanggal WIB sesuai checked_in_at.
--    Setelah langkah 1, tanggal WIB per siswa terdaftar dijamin unik.
update check_ins
set checkin_date = (checked_in_at at time zone 'Asia/Jakarta')::date
where checkin_date <> (checked_in_at at time zone 'Asia/Jakarta')::date;

-- 3) morning_records: tanggal dihitung dari checkin_at (timestamp absolut).
--    a) hapus duplikat hari-WIB (id lebih besar kalah) — memakai tanggal
--       tujuan (dari checkin_at bila ada, selain itu tanggal apa adanya).
with mapped as (
  select id,
         coalesce((checkin_at at time zone 'Asia/Jakarta')::date, tanggal) as tgl_final,
         row_number() over (
           partition by student_id,
             coalesce((checkin_at at time zone 'Asia/Jakarta')::date, tanggal)
           order by id
         ) as rn
  from morning_records
)
delete from morning_records m
using mapped
where m.id = mapped.id and mapped.rn > 1;

--    b) geser tanggal ke WIB (hanya baris yang punya checkin_at).
update morning_records
set tanggal = (checkin_at at time zone 'Asia/Jakarta')::date
where checkin_at is not null
  and tanggal <> (checkin_at at time zone 'Asia/Jakarta')::date;

-- 4) Hitung ulang cache poin SEMUA siswa dari morning_records.
do $$
declare
  r record;
begin
  for r in select distinct student_id from morning_records loop
    perform hitung_poin_siswa(r.student_id);
  end loop;
end
$$;

/* ================================================================
   12k. BACKFILL: SEMUA CHECK-IN LAMA YANG SUDAH TERTAUT KE SISWA
   ================================================================
   Sebelum perubahan ini, hanya check-in TERAWAL per hari yang masuk ke
   morning_records. Blok ini menambahkan semua check-in lama yang sudah
   tertaut ke siswa, tanpa menghapus catatan yang sudah ada.
   Idempotent: on conflict (student_id, tanggal) do nothing.

   Sebelum menjalankan di database produksi, cek dulu apakah ada check-in
   setelah jam tutup (contoh 06:40):
     select count(*) as checkin_setelah_0640
     from check_ins
     where (checked_in_at at time zone 'Asia/Jakarta')::time >= '06:40';
   Jika hasilnya bukan 0, tinjau dulu apakah check-in tersebut ikut
   di-backfill atau perlu filter waktu.
   ================================================================ */

insert into morning_records
  (student_id, tanggal, nama, kelas, source, checkin_at)
select
  c.student_id,
  c.checkin_date,
  s.nama,
  coalesce(s.kelas, ''),
  'checkin',
  c.checked_in_at
from check_ins c
join students s on s.id = c.student_id
where c.student_id is not null
on conflict (student_id, tanggal) do nothing;

-- Hitung ulang cache poin semua siswa (1 catatan = 1 poin).
update students s
set poin_apresiasi = coalesce((
  select count(*)
  from morning_records m
  where m.student_id = s.id
), 0);

/* ================================================================
   12l. KOREKSI: SISWA 0 POIN YANG SUDAH PERNAH CHECK-IN
   ================================================================
   Saat aturan lama masih berlaku, hanya check-in TERAWAL per hari yang
   masuk ke morning_records (dan 2 catatan baru dihitung 1 poin). Siswa
   yang pernah check-in tetapi tidak pernah menjadi yang terawal bisa
   tetap 0 poin.

   Blok ini memberi TEPAT 1 poin kepada setiap siswa yang:
     - saat ini masih 0 poin (belum punya morning_records), dan
     - punya minimal satu check-in (tertaut lewat student_id, atau
       check-in manual lama yang belum tertaut dan cocok lewat nama+kelas).

   Yang ditambahkan hanya SATU catatan per siswa, pada tanggal check-in
   paling awal, memakai jam check-in aslinya. Jadi siswa tersebut tidak
   langsung mendapat poin dari seluruh riwayat check-in-nya.

   Idempotent:
     - siswa yang sudah punya morning_records tidak diproses lagi;
     - on conflict (student_id, tanggal) do nothing.

   Catatan: blok 12k di atas sudah membackfill semua check-in tertaut.
   Blok ini adalah jaring pengaman untuk siswa yang masih 0 poin,
   terutama check-in manual lama yang belum tertaut ke tabel students.
   ================================================================ */

do $$
declare
  r record;
  v_diberi int := 0;
  v_rows int;
begin
  for r in
    select distinct on (s.id)
      s.id as student_id,
      s.nama,
      coalesce(s.kelas, '') as kelas,
      c.checkin_date as tanggal,
      c.checked_in_at
    from students s
    join check_ins c on (
      c.student_id = s.id
      or (
        c.student_id is null
        and regexp_replace(lower(trim(coalesce(c.nama_manual, ''))), '\s+', ' ', 'g')
          = regexp_replace(lower(trim(s.nama)), '\s+', ' ', 'g')
        and regexp_replace(lower(trim(coalesce(c.kelas_manual, ''))), '\s+', ' ', 'g')
          = regexp_replace(lower(trim(coalesce(s.kelas, ''))), '\s+', ' ', 'g')
      )
    )
    where s.poin_apresiasi = 0
      and not exists (
        select 1 from morning_records m where m.student_id = s.id
      )
    order by s.id, c.checked_in_at asc, c.id asc
  loop
    insert into morning_records
      (student_id, tanggal, nama, kelas, source, checkin_at)
    values
      (r.student_id, r.tanggal, r.nama, r.kelas, 'checkin', r.checked_in_at)
    on conflict (student_id, tanggal) do nothing;

    get diagnostics v_rows = row_count;
    if v_rows > 0 then
      v_diberi := v_diberi + 1;
      raise notice 'Poin 1 diberikan: % (%) - %', r.nama, r.kelas, r.tanggal;
    end if;
  end loop;

  raise notice 'Total siswa 0 poin yang diberi 1 poin: %', v_diberi;
end
$$;

-- Hitung ulang cache poin semua siswa setelah koreksi.
update students s
set poin_apresiasi = coalesce((
  select count(*)
  from morning_records m
  where m.student_id = s.id
), 0);

-- Verifikasi: query ini harus mengembalikan 0 baris setelah blok 12l.
-- select s.id, s.nama, s.kelas, s.poin_apresiasi
-- from students s
-- where s.poin_apresiasi = 0
--   and exists (
--     select 1 from check_ins c
--     where c.student_id = s.id
--        or (
--          c.student_id is null
--          and regexp_replace(lower(trim(coalesce(c.nama_manual, ''))), '\s+', ' ', 'g')
--            = regexp_replace(lower(trim(s.nama)), '\s+', ' ', 'g')
--          and regexp_replace(lower(trim(coalesce(c.kelas_manual, ''))), '\s+', ' ', 'g')
--            = regexp_replace(lower(trim(coalesce(s.kelas, ''))), '\s+', ' ', 'g')
--        )
--   )
-- order by s.nama;

/* ================================================================
   13. JADWAL PIKET — DIHAPUS
   ================================================================
   Jadwal petugas kini lengkap di program kerja "Jadwal Petugas
   Gerbang" (jadwal-gerbang/). Bagian jadwal piket di halaman apresiasi
   "Berangkat Pagi" dihapus, jadi tabel & fungsinya dibuang dari DB.

   Blok drop ini idempotent — aman dijalankan berkali-kali, baik pada
   project baru (belum pernah ada) maupun project lama yang sudah punya
   tabel `piket_schedule`.
   ================================================================ */

drop function if exists list_piket();
drop function if exists hapus_piket_tanggal(date);
drop function if exists simpan_piket_tanggal(date, bigint[]);
drop table if exists piket_schedule;

/* ================================================================
   9. CONTOH / CARA MENGISI DATA SISWA (tanpa NIS)
   ================================================================
   Cara termudah: Supabase Dashboard -> Table Editor -> students ->
   Insert row, isi kolom `nama` dan `kelas` (kolom `nis` boleh dikosongkan
   HANYA jika constraint unique mengizinkan; karena `nis` not null unik,
   isi saja dengan nilai unik apa pun, mis. 'S001', 'S002' — tidak dipakai
   oleh aplikasi).
   Atau lewat SQL seperti contoh berikut:
*/
/*
insert into students (nis, nama, kelas, aktif) values
  ('S001', 'Eky Sadewa',  'XI TKJ 2', true),
  ('S002', 'Andi Saputra', 'XI TKJ 1', true),
  ('S003', 'Citra Dewi',  'X TKJ 1',  true)
on conflict (nis) do nothing;
*/

-- Contoh data lama (opsional, tetap dipertahankan)
insert into students (nis, nama, kelas, jurusan, jk) values
('2026001', 'Andi Saputra', 'X RPL', 'RPL', 'L')
on conflict (nis) do nothing;
insert into students (nis, nama, kelas, jurusan, jk) values
('2026002', 'Budi Santoso', 'X TKJ', 'TKJ', 'L')
on conflict (nis) do nothing;
insert into students (nis, nama, kelas, jurusan, jk) values
('2026003', 'Citra Dewi', 'X AKL', 'AKL', 'P')
on conflict (nis) do nothing;

/* ================================================================
   14. JADWAL PETUGAS GERBANG (OSIS)
   ================================================================
   Penyimpanan server-side untuk modul "Jadwal Petugas Gerbang"
   (jadwal-gerbang/). Menggantikan localStorage sehingga data jadwal,
   anggota, dan pengaturan tersinkronisasi secara universal.
   ================================================================ */

-- 14a. Tabel Anggota Petugas Gerbang
create table if not exists gerbang_anggota (
  id bigint generated always as identity primary key,
  nama text not null,
  jk text not null check (jk in ('L','P')),
  kelas text not null default '10' check (kelas in ('10','11')),
  no_hp text default '',
  aktif boolean not null default true,
  created_at timestamptz default now()
);

create unique index if not exists idx_gerbang_anggota_nama_unique
  on gerbang_anggota (lower(trim(nama)));

-- 14b. Tabel Pengaturan Jadwal Gerbang (1 baris id=1)
create table if not exists gerbang_setting (
  id int primary key default 1 check (id = 1),
  tgl_mulai date default '2026-10-07',
  per_hari int default 4 check (per_hari = 4),
  jam_mulai text default '06:30',
  jam_selesai text default '07:00',
  hari_aktif int[] default array[1,2,3,4,5],
  hari_libur text default '',
  tpl_wa text default '',
  updated_at timestamptz default now()
);

insert into gerbang_setting (id, tgl_mulai, per_hari, jam_mulai, jam_selesai, hari_aktif, hari_libur, tpl_wa)
values (
  1,
  '2026-10-07',
  4,
  '06:30',
  '07:00',
  array[1,2,3,4,5],
  '',
  'Nama-nama di bawah ini adalah petugas gerbang hari ini, {tanggal}:' || E'\n' || '{daftar}' || E'\n' || 'Mohon konfirmasi. Terima kasih.' || E'\n\n' || '#PetugasGerbang #{tanggal} #{waktu}'
)
on conflict (id) do nothing;

-- 14c. Tabel Jadwal Petugas Gerbang
create table if not exists gerbang_jadwal (
  tanggal date primary key,
  petugas bigint[] not null,
  status text not null default 'belum' check (status in ('belum','berhalangan','butuh-ganti')),
  created_at timestamptz default now(),
  updated_at timestamptz default now()
);

create index if not exists idx_gerbang_jadwal_tanggal on gerbang_jadwal(tanggal);

-- 14d. Tabel Periode Berhalangan Petugas Gerbang
create table if not exists gerbang_berhalangan (
  id bigint generated always as identity primary key,
  anggota_id bigint references gerbang_anggota(id) on delete cascade not null,
  tanggal date not null,
  keterangan text default '',
  created_at timestamptz default now(),
  unique (anggota_id, tanggal)
);

create index if not exists idx_gerbang_berhalangan_anggota on gerbang_berhalangan(anggota_id);
create index if not exists idx_gerbang_berhalangan_tanggal on gerbang_berhalangan(tanggal);

-- 14e. Seed 42 Anggota Petugas Gerbang (idempotent)
insert into gerbang_anggota (nama, jk, kelas, no_hp, aktif)
values
  ('Affifah Fitria H', 'P', '10', '', true),
  ('Albertus Alkasih', 'P', '10', '', true),
  ('Ayra Nazhwa Nathania', 'P', '10', '', true),
  ('Ayu Alvianti', 'P', '10', '', true),
  ('Ayu Safina', 'P', '10', '', true),
  ('Calysta Citra Christiyani', 'P', '10', '', true),
  ('Carol Valeri Syibilla', 'P', '10', '', true),
  ('Celsy Wulandari', 'P', '10', '', true),
  ('Chikita Melody Elis Saputri', 'P', '10', '', true),
  ('Clarisa Adelia Afianti', 'P', '10', '', true),
  ('Dika Pratama', 'L', '10', '', true),
  ('Dinda Ramadanti', 'P', '10', '', true),
  ('Elza Chika Amara', 'P', '10', '', true),
  ('Hengki Kanegi', 'L', '10', '', true),
  ('Ida Safira', 'P', '10', '', true),
  ('Jerda Perkasa', 'L', '10', '', true),
  ('Jheslin Sonya Pratama', 'P', '10', '', true),
  ('Kelvin Kurniawan', 'L', '10', '', true),
  ('Kirania Amanda Rahma', 'P', '10', '', true),
  ('M. Ridho Saputra', 'L', '10', '', true),
  ('Melly Hasanah', 'P', '10', '', true),
  ('Mesya Agia Putri', 'P', '10', '', true),
  ('Mutiara Oktaviana', 'P', '10', '', true),
  ('Nayla Ansania', 'P', '10', '', true),
  ('Putri Habsari', 'P', '10', '', true),
  ('Restu Wulan Ningrum', 'P', '10', '', true),
  ('Reza Prasetya', 'L', '10', '', true),
  ('Safira Azzhara', 'P', '10', '', true),
  ('Sava Fitria Ramadhani', 'P', '10', '', true),
  ('Shafa Alya Fadilah', 'P', '10', '', true),
  ('Tia Desvita Rahayu', 'P', '10', '', true),
  ('Yuanita Artanti Etika Arundati', 'P', '10', '', true),
  ('Yunita Sari', 'P', '10', '', true),
  ('Bintang Rizky Hary Pratama', 'L', '11', '', true),
  ('Cinta Anggy Kharisma', 'P', '11', '', true),
  ('Elsa Devita Sari', 'P', '11', '', true),
  ('Fathiyah Hasna Saputri', 'P', '11', '', true),
  ('Naela Lutfiah Setiawan', 'P', '11', '', true),
  ('Novia Hairunisa', 'P', '11', '', true),
  ('Putri Jene', 'P', '11', '', true),
  ('Rifkan Ari Saputra', 'L', '11', '', true),
  ('Rindu Bayu Segara', 'P', '11', '', true)
on conflict (lower(trim(nama))) do update set
  jk = excluded.jk,
  kelas = excluded.kelas;

-- Rename jika ada data lama bernama Daffa
update gerbang_anggota
set nama = 'Bintang Rizky Hary Pratama', kelas = '11'
where lower(trim(nama)) = 'daffa rizky hary pratama';

-- 14f. RPC Functions untuk Jadwal Gerbang

-- Muat seluruh state jadwal gerbang dalam satu panggilan JSON
create or replace function gerbang_get_state()
returns jsonb
language plpgsql
security definer
as $$
declare
  v_anggota jsonb;
  v_jadwal jsonb;
  v_berhalangan jsonb;
  v_brhl_ket jsonb;
  v_hitung jsonb;
  v_setting jsonb;
begin
  -- Anggota terdaftar
  select coalesce(jsonb_agg(
    jsonb_build_object(
      'id', a.id::text,
      'nama', a.nama,
      'jk', a.jk,
      'kelas', a.kelas,
      'no_hp', coalesce(a.no_hp, ''),
      'aktif', a.aktif
    ) order by a.nama asc
  ), '[]'::jsonb)
  into v_anggota
  from gerbang_anggota a;

  -- Jadwal harian
  select coalesce(
    jsonb_object_agg(
      to_char(j.tanggal, 'YYYY-MM-DD'),
      jsonb_build_object(
        'petugas', (
          select coalesce(jsonb_agg(pid::text), '[]'::jsonb)
          from unnest(j.petugas) as pid
        ),
        'status', j.status
      )
    ),
    '{}'::jsonb
  )
  into v_jadwal
  from gerbang_jadwal j;

  -- Periode berhalangan per anggota
  select coalesce(
    jsonb_object_agg(
      sub.anggota_id::text,
      sub.dates
    ),
    '{}'::jsonb
  )
  into v_berhalangan
  from (
    select b.anggota_id, jsonb_agg(to_char(b.tanggal, 'YYYY-MM-DD') order by b.tanggal asc) as dates
    from gerbang_berhalangan b
    group by b.anggota_id
  ) sub;

  -- Keterangan berhalangan terakhir per anggota
  select coalesce(
    jsonb_object_agg(
      sub.anggota_id::text,
      sub.keterangan
    ),
    '{}'::jsonb
  )
  into v_brhl_ket
  from (
    select distinct on (b.anggota_id) b.anggota_id, b.keterangan
    from gerbang_berhalangan b
    where coalesce(b.keterangan, '') <> ''
    order by b.anggota_id, b.tanggal desc
  ) sub;

  -- Hitung otomatis total penugasan per anggota dari jadwal aktif (bebas drift)
  select coalesce(
    jsonb_object_agg(sub.pid::text, sub.total),
    '{}'::jsonb
  )
  into v_hitung
  from (
    select pid, count(*) as total
    from gerbang_jadwal j,
         unnest(j.petugas) as pid
    group by pid
  ) sub;

  -- Setting jadwal
  select jsonb_build_object(
    'tglMulai', to_char(coalesce(s.tgl_mulai, '2026-10-07'::date), 'YYYY-MM-DD'),
    'perHari', coalesce(s.per_hari, 4),
    'jamMulai', coalesce(s.jam_mulai, '06:30'),
    'jamSelesai', coalesce(s.jam_selesai, '07:00'),
    'hariAktif', coalesce(to_jsonb(s.hari_aktif), '[1,2,3,4,5]'::jsonb),
    'hariLibur', coalesce(s.hari_libur, ''),
    'tplWa', coalesce(s.tpl_wa, '')
  )
  into v_setting
  from gerbang_setting s
  where s.id = 1;

  if v_setting is null then
    v_setting := jsonb_build_object(
      'tglMulai', '2026-10-07',
      'perHari', 4,
      'jamMulai', '06:30',
      'jamSelesai', '07:00',
      'hariAktif', '[1,2,3,4,5]'::jsonb,
      'hariLibur', '',
      'tplWa', ''
    );
  end if;

  return jsonb_build_object(
    'anggota', v_anggota,
    'jadwal', v_jadwal,
    'berhalangan', v_berhalangan,
    'brhlKet', v_brhl_ket,
    'hitung', v_hitung,
    'setting', v_setting
  );
end;
$$;

-- Tambah / ubah data anggota
create or replace function gerbang_simpan_anggota(
  p_id bigint default null,
  p_nama text default '',
  p_jk text default 'P',
  p_kelas text default '10',
  p_no_hp text default ''
)
returns jsonb
language plpgsql
security definer
as $$
declare
  v_nama text;
  v_jk text;
  v_kelas text;
  v_no_hp text;
  v_row gerbang_anggota;
begin
  v_nama := trim(coalesce(p_nama, ''));
  if length(v_nama) < 2 then
    return jsonb_build_object('error', 'Nama minimal 2 karakter');
  end if;

  v_jk := upper(trim(coalesce(p_jk, 'P')));
  if v_jk not in ('L', 'P') then
    return jsonb_build_object('error', 'Jenis kelamin harus L atau P');
  end if;

  v_kelas := trim(coalesce(p_kelas, '10'));
  if v_kelas not in ('10', '11') then
    v_kelas := '10';
  end if;

  v_no_hp := trim(coalesce(p_no_hp, ''));

  if p_id is not null and p_id > 0 then
    if exists (select 1 from gerbang_anggota where lower(trim(nama)) = lower(v_nama) and id <> p_id) then
      return jsonb_build_object('error', 'Nama sudah digunakan oleh anggota lain');
    end if;

    update gerbang_anggota
    set nama = v_nama, jk = v_jk, kelas = v_kelas, no_hp = v_no_hp
    where id = p_id
    returning * into v_row;

    if not found then
      return jsonb_build_object('error', 'Anggota tidak ditemukan');
    end if;
  else
    if exists (select 1 from gerbang_anggota where lower(trim(nama)) = lower(v_nama)) then
      return jsonb_build_object('error', 'Nama sudah ada dalam daftar');
    end if;

    insert into gerbang_anggota (nama, jk, kelas, no_hp, aktif)
    values (v_nama, v_jk, v_kelas, v_no_hp, true)
    returning * into v_row;
  end if;

  return jsonb_build_object(
    'success', true,
    'anggota', jsonb_build_object(
      'id', v_row.id::text,
      'nama', v_row.nama,
      'jk', v_row.jk,
      'kelas', v_row.kelas,
      'no_hp', v_row.no_hp,
      'aktif', v_row.aktif
    )
  );
end;
$$;

-- Bulk import anggota dari array JSON
create or replace function gerbang_simpan_anggota_batch(p_items jsonb)
returns jsonb
language plpgsql
security definer
as $$
declare
  v_item jsonb;
  v_nama text;
  v_jk text;
  v_kelas text;
  v_no_hp text;
  v_tambah int := 0;
  v_gagal int := 0;
begin
  if jsonb_typeof(p_items) <> 'array' then
    return jsonb_build_object('error', 'Format data harus berupa array');
  end if;

  for v_item in select * from jsonb_array_elements(p_items)
  loop
    v_nama := trim(coalesce(v_item->>'nama', ''));
    v_jk := upper(trim(coalesce(v_item->>'jk', 'P')));
    if v_jk not in ('L', 'P') then v_jk := 'P'; end if;
    v_kelas := trim(coalesce(v_item->>'kelas', '10'));
    if v_kelas not in ('10', '11') then v_kelas := '10'; end if;
    v_no_hp := trim(coalesce(v_item->>'no_hp', ''));

    if length(v_nama) >= 2 then
      if not exists (select 1 from gerbang_anggota where lower(trim(nama)) = lower(v_nama)) then
        insert into gerbang_anggota (nama, jk, kelas, no_hp, aktif)
        values (v_nama, v_jk, v_kelas, v_no_hp, true);
        v_tambah := v_tambah + 1;
      else
        v_gagal := v_gagal + 1;
      end if;
    else
      v_gagal := v_gagal + 1;
    end if;
  end loop;

  return jsonb_build_object('success', true, 'tambah', v_tambah, 'gagal', v_gagal);
end;
$$;

-- Hapus anggota
create or replace function gerbang_hapus_anggota(p_id bigint)
returns jsonb
language plpgsql
security definer
as $$
begin
  delete from gerbang_anggota where id = p_id;
  return jsonb_build_object('success', true);
end;
$$;

-- Toggle status aktif anggota
create or replace function gerbang_toggle_anggota(p_id bigint)
returns jsonb
language plpgsql
security definer
as $$
declare
  v_new_aktif boolean;
begin
  update gerbang_anggota
  set aktif = not aktif
  where id = p_id
  returning aktif into v_new_aktif;

  if not found then
    return jsonb_build_object('error', 'Anggota tidak ditemukan');
  end if;

  return jsonb_build_object('success', true, 'aktif', v_new_aktif);
end;
$$;

-- Simpan atau update jadwal (bisa satu atau batch tanggal)
create or replace function gerbang_simpan_jadwal(p_items jsonb)
returns jsonb
language plpgsql
security definer
as $$
declare
  v_item jsonb;
  v_tgl date;
  v_petugas bigint[];
  v_status text;
  v_count int := 0;
begin
  if jsonb_typeof(p_items) <> 'array' then
    p_items := jsonb_build_array(p_items);
  end if;

  for v_item in select * from jsonb_array_elements(p_items)
  loop
    v_tgl := (v_item->>'tanggal')::date;
    select array_agg(x::bigint) into v_petugas
    from jsonb_array_elements_text(v_item->'petugas') as x;

    v_status := coalesce(v_item->>'status', 'belum');
    if v_status not in ('belum', 'berhalangan', 'butuh-ganti') then
      v_status := 'belum';
    end if;

    if v_tgl is not null and v_petugas is not null then
      insert into gerbang_jadwal (tanggal, petugas, status, updated_at)
      values (v_tgl, v_petugas, v_status, now())
      on conflict (tanggal) do update set
        petugas = excluded.petugas,
        status = excluded.status,
        updated_at = now();
      v_count := v_count + 1;
    end if;
  end loop;

  return jsonb_build_object('success', true, 'count', v_count);
end;
$$;

-- Hapus semua jadwal
create or replace function gerbang_hapus_semua_jadwal()
returns jsonb
language plpgsql
security definer
as $$
begin
  truncate table gerbang_jadwal;
  return jsonb_build_object('success', true);
end;
$$;

-- Simpan periode berhalangan anggota
create or replace function gerbang_simpan_berhalangan(
  p_anggota_id bigint,
  p_tgl_mulai date,
  p_tgl_selesai date,
  p_keterangan text default ''
)
returns jsonb
language plpgsql
security definer
as $$
declare
  v_cur date;
  v_added int := 0;
begin
  if p_tgl_selesai < p_tgl_mulai then
    return jsonb_build_object('error', 'Rentang tanggal tidak valid');
  end if;

  v_cur := p_tgl_mulai;
  while v_cur <= p_tgl_selesai loop
    insert into gerbang_berhalangan (anggota_id, tanggal, keterangan)
    values (p_anggota_id, v_cur, coalesce(p_keterangan, ''))
    on conflict (anggota_id, tanggal) do update set
      keterangan = excluded.keterangan;
    v_added := v_added + 1;
    v_cur := v_cur + interval '1 day';
  end loop;

  return jsonb_build_object('success', true, 'added', v_added);
end;
$$;

-- Hapus periode berhalangan (spesifik tanggal atau seluruh periode anggota)
create or replace function gerbang_hapus_berhalangan(
  p_anggota_id bigint,
  p_tanggal date default null
)
returns jsonb
language plpgsql
security definer
as $$
begin
  if p_tanggal is not null then
    delete from gerbang_berhalangan
    where anggota_id = p_anggota_id and tanggal = p_tanggal;
  else
    delete from gerbang_berhalangan
    where anggota_id = p_anggota_id;
  end if;
  return jsonb_build_object('success', true);
end;
$$;

-- Simpan pengaturan jadwal gerbang
create or replace function gerbang_simpan_setting(
  p_tgl_mulai date default '2026-10-07',
  p_per_hari int default 4,
  p_jam_mulai text default '06:30',
  p_jam_selesai text default '07:00',
  p_hari_aktif int[] default array[1,2,3,4,5],
  p_hari_libur text default '',
  p_tpl_wa text default ''
)
returns jsonb
language plpgsql
security definer
as $$
begin
  insert into gerbang_setting (id, tgl_mulai, per_hari, jam_mulai, jam_selesai, hari_aktif, hari_libur, tpl_wa, updated_at)
  values (
    1,
    coalesce(p_tgl_mulai, '2026-10-07'::date),
    coalesce(p_per_hari, 4),
    coalesce(p_jam_mulai, '06:30'),
    coalesce(p_jam_selesai, '07:00'),
    coalesce(p_hari_aktif, array[1,2,3,4,5]),
    coalesce(p_hari_libur, ''),
    coalesce(p_tpl_wa, ''),
    now()
  )
  on conflict (id) do update set
    tgl_mulai = excluded.tgl_mulai,
    per_hari = excluded.per_hari,
    jam_mulai = excluded.jam_mulai,
    jam_selesai = excluded.jam_selesai,
    hari_aktif = excluded.hari_aktif,
    hari_libur = excluded.hari_libur,
    tpl_wa = case when excluded.tpl_wa <> '' then excluded.tpl_wa else gerbang_setting.tpl_wa end,
    updated_at = now();

  return jsonb_build_object('success', true);
end;
$$;

-- Izin akses tabel dan fungsi untuk role anon & authenticated
grant all on gerbang_anggota, gerbang_setting, gerbang_jadwal, gerbang_berhalangan to anon, authenticated;
grant usage, select on all sequences in schema public to anon, authenticated;

-- =====================================================================
-- 15. NOTIFIKASI TELEGRAM — tiap ada check-in pagi baru
-- =====================================================================
-- Mengirim pesan ke Telegram setiap kali ada baris baru di tabel check_ins.
-- Pengiriman 100% di sisi server lewat ekstensi pg_net (HTTP async, jadi
-- tidak memperlambat / memblokir proses check-in siswa).
--
-- LANGKAH SETUP (sekali saja):
--   1. Chat @BotFather di Telegram -> /newbot -> simpan token bot.
--   2. Kirim pesan apa saja ke bot-mu, lalu buka:
--        https://api.telegram.org/bot<TOKEN>/getUpdates
--      dan catat angka "chat":{"id": ...} (chat pribadi = angka positif).
--   3. Jalankan file ini di Supabase SQL Editor.
--   4. Isi token & chat id lewat SQL Editor:
--        update app_settings
--           set telegram_bot_token = '123456:ABC...',
--               telegram_chat_id   = '123456789',
--               notify_enabled     = true
--         where id = 1;
--
-- Keamanan: token disimpan di tabel app_settings yang RLS-nya AKTIF dan
-- TANPA policy -> tidak bisa dibaca/ditulis lewat anon key (REST API).
-- Hanya fungsi security definer & SQL Editor yang dapat mengaksesnya.

-- 15a. Ekstensi pg_net (HTTP async). Dipasang di schema `extensions`.
create schema if not exists extensions;
create extension if not exists pg_net with schema extensions;

-- 15b. Tabel pengaturan aplikasi (1 baris, id=1).
create table if not exists app_settings (
  id int primary key default 1 check (id = 1),
  telegram_bot_token text default '',
  telegram_chat_id text default '',
  notify_enabled boolean not null default false,
  updated_at timestamptz default now()
);
insert into app_settings (id) values (1) on conflict (id) do nothing;

-- RLS aktif, TANPA policy + cabut hak -> anon/authenticated tidak bisa akses
-- langsung. Hanya security definer (pemilik tabel) & SQL Editor yang bisa.
alter table app_settings enable row level security;
revoke all on app_settings from anon, authenticated;

-- 15c. Fungsi trigger: kirim pesan Telegram untuk check-in baru.
create or replace function notify_telegram_checkin()
returns trigger
language plpgsql
security definer
set search_path = public, extensions, net
as $$
declare
  v_token text;
  v_chat text;
  v_enabled boolean;
  v_nama text;
  v_kelas text;
  v_jam text;
  v_text text;
begin
  select telegram_bot_token, telegram_chat_id, notify_enabled
    into v_token, v_chat, v_enabled
  from app_settings where id = 1;

  -- Lewati bila belum diaktifkan / belum dikonfigurasi.
  if coalesce(v_enabled, false) is not true
     or coalesce(trim(v_token), '') = ''
     or coalesce(trim(v_chat), '') = '' then
    return new;
  end if;

  v_nama  := coalesce(nullif(trim(new.nama_manual), ''), 'Siswa');
  v_kelas := coalesce(nullif(trim(new.kelas_manual), ''), '-');
  -- Jam ditampilkan dalam WIB (Asia/Jakarta), apa pun zona database.
  v_jam   := to_char(new.checked_in_at at time zone 'Asia/Jakarta', 'HH24:MI:SS');

  v_text := '🌅 Absen pagi baru' || chr(10) ||
            '👤 ' || v_nama || chr(10) ||
            '🏫 ' || v_kelas || chr(10) ||
            '🕐 ' || v_jam || ' WIB';

  -- Kirim via Telegram Bot API (async — request dieksekusi setelah commit).
  perform net.http_post(
    url  := 'https://api.telegram.org/bot' || v_token || '/sendMessage',
    body := jsonb_build_object(
              'chat_id', v_chat,
              'text', v_text,
              'disable_notification', false
            ),
    headers := '{"Content-Type": "application/json"}'::jsonb
  );

  return new;
exception
  when others then
    -- Notifikasi TIDAK boleh menggagalkan check-in siswa.
    raise warning 'notify_telegram_checkin gagal: %', SQLERRM;
    return new;
end;
$$;

-- 15d. Trigger AFTER INSERT pada check_ins.
drop trigger if exists trg_notify_telegram_checkin on check_ins;
create trigger trg_notify_telegram_checkin
  after insert on check_ins
  for each row
  execute function notify_telegram_checkin();
