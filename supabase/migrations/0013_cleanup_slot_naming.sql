-- ============================================================================
-- LPK CV. Fathan — Bersihkan kolom jadwal & rename slot_template_id (0013)
-- Jalankan di Supabase > SQL Editor setelah 0012_rename_slot_template_to_slot.sql.
--
-- Perubahan:
--   1. Hapus slot.urutan yang sudah tidak dipakai.
--   2. Hapus pembayaran.metode yang tidak pernah diisi/dibaca.
--   3. Rename booking.slot_template_id menjadi booking.slot_id.
--   4. Buat ulang RPC dengan nama kolom/parameter baru.
-- ============================================================================

begin;

-- ----------------------------------------------------------------------------
-- 1. Lepas function lama agar aman saat kolom diubah
-- ----------------------------------------------------------------------------
drop function if exists public.get_jadwal_tersedia(date);
drop function if exists public.get_booking_status(text, text);
drop function if exists public.create_booking(
  text,
  text,
  date,
  text,
  uuid,
  uuid,
  date
);

-- ----------------------------------------------------------------------------
-- 2. Hapus kolom yang tidak digunakan
-- ----------------------------------------------------------------------------
alter table public.slot
  drop column if exists urutan;

alter table public.pembayaran
  drop column if exists metode;

-- ----------------------------------------------------------------------------
-- 3. Rename kolom jadwal booking
-- ----------------------------------------------------------------------------
alter table public.booking
  rename column slot_template_id to slot_id;

do $$
declare
  r record;
begin
  for r in
    select conname
    from pg_constraint
    where conrelid = 'public.booking'::regclass
      and conname like '%slot_template_id%'
  loop
    execute format(
      'alter table public.booking rename constraint %I to %I',
      r.conname,
      replace(r.conname, 'slot_template_id', 'slot_id')
    );
  end loop;
end;
$$;

-- ----------------------------------------------------------------------------
-- 4. get_jadwal_tersedia tanpa urutan
-- ----------------------------------------------------------------------------
create function public.get_jadwal_tersedia(p_tanggal date)
returns table (
  slot_id uuid,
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
    on b.slot_id = st.id
    and b.tanggal_latihan = p_tanggal
  where st.status_aktif = true
  group by
    st.id,
    st.jam_mulai,
    st.jam_selesai,
    st.kapasitas
  order by st.jam_mulai, st.jam_selesai;
$$;

revoke all on function public.get_jadwal_tersedia(date) from public;
grant execute on function public.get_jadwal_tersedia(date) to anon, authenticated;

-- ----------------------------------------------------------------------------
-- 5. create_booking dengan p_slot_id
-- ----------------------------------------------------------------------------
create function public.create_booking(
  p_nama text,
  p_no_wa text,
  p_tanggal_lahir date,
  p_alamat text,
  p_paket_id uuid,
  p_slot_id uuid,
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
  where id = p_slot_id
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
    hashtext(p_tanggal_latihan::text || ':' || p_slot_id::text)::bigint
  );

  select count(*)::int
  into v_terpakai
  from public.booking
  where slot_id = p_slot_id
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
    slot_id,
    tanggal_latihan,
    status,
    biaya_tambahan,
    tgl_booking
  )
  values (
    v_kode,
    v_customer_id,
    p_paket_id,
    p_slot_id,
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
-- 6. get_booking_status dengan booking.slot_id
-- ----------------------------------------------------------------------------
create function public.get_booking_status(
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

  if v_booking.slot_id is not null then
    select jam_mulai, jam_selesai
    into v_jam_mulai, v_jam_selesai
    from public.slot
    where id = v_booking.slot_id;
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

notify pgrst, 'reload schema';

commit;
