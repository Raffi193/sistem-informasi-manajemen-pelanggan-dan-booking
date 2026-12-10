-- ============================================================================
-- LPK CV. Fathan — Bersihkan tabel slot lama & rename slot_template (0012)
-- Jalankan di Supabase > SQL Editor setelah 0011_booking_night_surcharge.sql.
--
-- Perubahan:
--   1. Hapus kolom legacy booking.slot_id.
--   2. Hapus tabel legacy public.slot.
--   3. Rename public.slot_template menjadi public.slot.
--   4. Rapikan nama constraint dan policy tabel jadwal.
--   5. Buat ulang RPC yang menyebut slot_template.
--
-- Catatan:
--   - Kolom booking.slot_template_id sengaja dipertahankan agar kontrak API
--     dan halaman booking yang sudah berjalan tidak perlu diubah.
--   - Tabel public.slot baru berisi template jam, bukan jadwal per tanggal.
-- ============================================================================

begin;

-- ----------------------------------------------------------------------------
-- 1. Lepas relasi booking ke tabel slot lama
-- ----------------------------------------------------------------------------
alter table if exists public.booking
  drop column if exists slot_id;

-- Hapus overload create_booking lama yang masih memakai tabel slot.
drop function if exists public.create_booking(text, text, text, uuid, uuid);
drop function if exists public.create_booking(text, text, date, text, uuid, uuid);

-- ----------------------------------------------------------------------------
-- 2. Tabel slot lama sudah tidak dipakai aplikasi
-- ----------------------------------------------------------------------------
drop table if exists public.slot;

-- ----------------------------------------------------------------------------
-- 3. Nama tabel final: slot
-- ----------------------------------------------------------------------------
alter table public.slot_template rename to slot;

-- Rapikan nama constraint: slot_template_* -> slot_*
do $$
declare
  r record;
begin
  for r in
    select conname
    from pg_constraint
    where conrelid = 'public.slot'::regclass
      and conname like 'slot_template_%'
  loop
    execute format(
      'alter table public.slot rename constraint %I to %I',
      r.conname,
      replace(r.conname, 'slot_template', 'slot')
    );
  end loop;
end;
$$;

-- Rapikan nama policy: slot_template_* -> slot_*
do $$
begin
  if exists (
    select 1
    from pg_policies
    where schemaname = 'public'
      and tablename = 'slot'
      and policyname = 'slot_template_read'
  ) then
    alter policy "slot_template_read" on public.slot rename to "slot_read";
  end if;

  if exists (
    select 1
    from pg_policies
    where schemaname = 'public'
      and tablename = 'slot'
      and policyname = 'slot_template_admin'
  ) then
    alter policy "slot_template_admin" on public.slot rename to "slot_admin";
  end if;
end;
$$;

-- Pastikan hak akses tetap sama setelah rename.
grant select on public.slot to anon;
grant select, insert, update, delete on public.slot to authenticated;

-- ----------------------------------------------------------------------------
-- 4. create_booking memakai tabel public.slot
-- ----------------------------------------------------------------------------
create or replace function public.create_booking(
  p_nama text,
  p_no_wa text,
  p_tanggal_lahir date,
  p_alamat text,
  p_paket_id uuid,
  p_slot_template_id uuid,
  p_tanggal_latihan date
)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v_slot public.slot%rowtype;
  v_customer_id uuid;
  v_booking_id uuid;
  v_kode text;
  v_terpakai int;
  v_harga int;
  v_biaya_tambahan int;
  v_today date := (now() at time zone 'Asia/Jakarta')::date;
begin
  if nullif(btrim(coalesce(p_nama, '')), '') is null then
    raise exception 'NAMA_WAJIB';
  end if;

  if nullif(btrim(coalesce(p_no_wa, '')), '') is null then
    raise exception 'NO_WA_WAJIB';
  end if;

  if p_tanggal_lahir is null then
    raise exception 'TANGGAL_LAHIR_WAJIB';
  end if;

  if p_tanggal_lahir >= v_today then
    raise exception 'TANGGAL_LAHIR_TIDAK_VALID';
  end if;

  if nullif(btrim(coalesce(p_alamat, '')), '') is null then
    raise exception 'ALAMAT_WAJIB';
  end if;

  if char_length(btrim(p_alamat)) > 500 then
    raise exception 'ALAMAT_TERLALU_PANJANG';
  end if;

  if p_tanggal_latihan is null or p_tanggal_latihan < v_today then
    raise exception 'TANGGAL_TIDAK_VALID';
  end if;

  select harga
  into v_harga
  from public.paket
  where id = p_paket_id
    and status_aktif = true;

  if not found then
    raise exception 'PAKET_TIDAK_DITEMUKAN';
  end if;

  select *
  into v_slot
  from public.slot
  where id = p_slot_template_id
    and status_aktif = true
  for share;

  if not found then
    raise exception 'SLOT_TIDAK_DITEMUKAN';
  end if;

  v_biaya_tambahan := case
    when v_slot.jam_mulai >= time '18:00' then 20000
    else 0
  end;

  perform pg_advisory_xact_lock(
    hashtext(p_tanggal_latihan::text || ':' || p_slot_template_id::text)::bigint
  );

  select count(*)::int
  into v_terpakai
  from public.booking
  where slot_template_id = p_slot_template_id
    and tanggal_latihan = p_tanggal_latihan
    and status not in ('ditolak', 'batal');

  if v_terpakai >= v_slot.kapasitas then
    raise exception 'SLOT_PENUH';
  end if;

  insert into public.customer (nama, no_wa, alamat, tanggal_lahir, status)
  values (
    btrim(p_nama),
    btrim(p_no_wa),
    btrim(p_alamat),
    p_tanggal_lahir,
    'calon'
  )
  on conflict (no_wa) do update
    set nama = excluded.nama,
        alamat = excluded.alamat,
        tanggal_lahir = excluded.tanggal_lahir
  returning id into v_customer_id;

  v_kode := upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8));

  insert into public.booking (
    kode_booking,
    customer_id,
    paket_id,
    slot_template_id,
    tanggal_latihan,
    status,
    biaya_tambahan,
    tgl_booking
  )
  values (
    v_kode,
    v_customer_id,
    p_paket_id,
    p_slot_template_id,
    p_tanggal_latihan,
    'menunggu_pembayaran',
    v_biaya_tambahan,
    now()
  )
  returning id into v_booking_id;

  return json_build_object(
    'booking_id', v_booking_id,
    'kode_booking', v_kode,
    'tanggal_latihan', p_tanggal_latihan,
    'jam_mulai', v_slot.jam_mulai,
    'jam_selesai', v_slot.jam_selesai,
    'biaya_tambahan', v_biaya_tambahan,
    'total_biaya', v_harga + v_biaya_tambahan
  );
end;
$$;

revoke all on function public.create_booking(
  text,
  text,
  date,
  text,
  uuid,
  uuid,
  date
) from public, anon, authenticated;
grant execute on function public.create_booking(
  text,
  text,
  date,
  text,
  uuid,
  uuid,
  date
) to service_role;

-- ----------------------------------------------------------------------------
-- 5. get_jadwal_tersedia memakai tabel public.slot
-- ----------------------------------------------------------------------------
create or replace function public.get_jadwal_tersedia(p_tanggal date)
returns table (
  slot_template_id uuid,
  urutan smallint,
  jam_mulai time,
  jam_selesai time,
  kapasitas smallint,
  biaya_tambahan int,
  terpakai int,
  sisa int,
  tersedia boolean
)
language sql
security definer
set search_path = public
stable
as $$
  select
    st.id,
    st.urutan,
    st.jam_mulai,
    st.jam_selesai,
    st.kapasitas,
    case when st.jam_mulai >= time '18:00' then 20000 else 0 end as biaya_tambahan,
    (count(b.id) filter (where b.status not in ('ditolak', 'batal')))::int as terpakai,
    greatest(
      st.kapasitas
        - (count(b.id) filter (where b.status not in ('ditolak', 'batal')))::int,
      0
    )::int as sisa,
    (
      st.kapasitas
        - (count(b.id) filter (where b.status not in ('ditolak', 'batal')))::int
    ) > 0 as tersedia
  from public.slot st
  left join public.booking b
    on b.slot_template_id = st.id
    and b.tanggal_latihan = p_tanggal
  where st.status_aktif = true
  group by
    st.id,
    st.urutan,
    st.jam_mulai,
    st.jam_selesai,
    st.kapasitas
  order by st.jam_mulai, st.jam_selesai;
$$;

revoke all on function public.get_jadwal_tersedia(date) from public;
grant execute on function public.get_jadwal_tersedia(date) to anon, authenticated;

-- ----------------------------------------------------------------------------
-- 6. get_booking_status memakai tabel public.slot
-- ----------------------------------------------------------------------------
create or replace function public.get_booking_status(
  p_kode text,
  p_no_wa text
)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v_booking public.booking%rowtype;
  v_jam_mulai time;
  v_jam_selesai time;
begin
  select b.* into v_booking
  from public.booking b
  join public.customer c on c.id = b.customer_id
  where b.kode_booking = upper(trim(p_kode))
    and c.no_wa = trim(p_no_wa);

  if not found then
    return null;
  end if;

  if v_booking.slot_template_id is not null then
    select jam_mulai, jam_selesai
    into v_jam_mulai, v_jam_selesai
    from public.slot
    where id = v_booking.slot_template_id;
  end if;

  return json_build_object(
    'kode_booking', v_booking.kode_booking,
    'status', v_booking.status,
    'tgl_booking', v_booking.tgl_booking,
    'tanggal_latihan', v_booking.tanggal_latihan,
    'jam_mulai', v_jam_mulai,
    'jam_selesai', v_jam_selesai
  );
end;
$$;

revoke all on function public.get_booking_status(text, text) from public;
grant execute on function public.get_booking_status(text, text) to anon, authenticated;

-- PostgREST perlu tahu skema berubah.
notify pgrst, 'reload schema';

commit;
