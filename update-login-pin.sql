-- =====================================================================
--  UPDATE: login peserta pakai KODE + NAMA + PIN (tanpa akun Google)
--  Jalankan SEKALI di Supabase > SQL Editor > New query > Run.
--  PERHATIAN: menghapus semua data peserta & hasil tryout yang ada
--  (kode akses dan soal TIDAK dihapus).
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- 1. Bersihkan data peserta lama (akun Google uji coba)
delete from public.attempts;
delete from public.seats;
delete from public.profiles where user_id not in (select user_id from public.admins);

-- 2. Kursi sekarang punya nama + PIN
alter table public.seats add column if not exists name         text;
alter table public.seats add column if not exists pin_hash     text;
alter table public.seats add column if not exists fail_count   int not null default 0;
alter table public.seats add column if not exists locked_until timestamptz;
create unique index if not exists seats_code_name_uq on public.seats(code, lower(name));

drop function if exists public.redeem_voucher(uuid, text);
drop function if exists public.admin_remove_seat(uuid, text, text);

-- 3. Fungsi bantu
create or replace function public._norm_name(p text) returns text
language sql immutable set search_path = public as $$
  select regexp_replace(trim(coalesce(p, '')), '\s+', ' ', 'g')
$$;

create or replace function public._set_session(p_uid uuid, p_token uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  insert into profiles(user_id, active_session, updated_at) values (p_uid, p_token, now())
  on conflict (user_id) do update set active_session = excluded.active_session, updated_at = now();
end $$;

-- 4. Daftar pertama kali: kode + nama + PIN baru (mengambil 1 dari 3 kursi)
create or replace function public.join_seat(p_token uuid, p_code text, p_name text, p_pin text) returns json
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); v vouchers; n int;
        c text := upper(trim(coalesce(p_code, ''))); nm text := _norm_name(p_name);
begin
  if uid is null then raise exception 'NOT_LOGGED_IN'; end if;
  if p_token is null then raise exception 'TOKEN_KOSONG'; end if;
  if length(nm) < 2 or length(nm) > 30 then raise exception 'NAMA_TIDAK_VALID'; end if;
  if coalesce(p_pin, '') !~ '^[0-9]{4,6}$' then raise exception 'PIN_TIDAK_VALID'; end if;
  if exists(select 1 from seats where user_id = uid) then raise exception 'SUDAH_PUNYA_KODE'; end if;
  select * into v from vouchers where code = c for update;          -- cegah rebutan kursi
  if not found then raise exception 'KODE_TIDAK_VALID'; end if;
  if exists(select 1 from seats where code = c and lower(name) = lower(nm)) then raise exception 'NAMA_SUDAH_ADA'; end if;
  select count(*) into n from seats where code = c;
  if n >= v.max_seats then raise exception 'KODE_PENUH'; end if;
  insert into seats(user_id, code, name, pin_hash)
  values (uid, c, nm, extensions.crypt(p_pin, extensions.gen_salt('bf', 8)));
  perform _set_session(uid, p_token);
  return json_build_object('code', c, 'used', n + 1, 'max', v.max_seats);
end $$;

-- 5. Masuk lagi (perangkat mana pun): kode + nama + PIN.
--    Perangkat sebelumnya otomatis keluar. 5x PIN salah = terkunci 15 menit.
create or replace function public.login_seat(p_token uuid, p_code text, p_name text, p_pin text) returns json
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); s seats; old uuid;
        c text := upper(trim(coalesce(p_code, ''))); nm text := _norm_name(p_name);
begin
  if uid is null then raise exception 'NOT_LOGGED_IN'; end if;
  if p_token is null then raise exception 'TOKEN_KOSONG'; end if;
  if coalesce(p_pin, '') !~ '^[0-9]{4,6}$' then raise exception 'PIN_TIDAK_VALID'; end if;
  select * into s from seats where code = c and lower(name) = lower(nm) for update;
  if not found then raise exception 'DATA_LOGIN_SALAH'; end if;
  if s.locked_until is not null and s.locked_until > now() then raise exception 'TERKUNCI'; end if;
  old := s.user_id;
  if s.pin_hash is null then
    -- PIN direset admin: PIN yang diketik sekarang menjadi PIN baru
    update seats set pin_hash = extensions.crypt(p_pin, extensions.gen_salt('bf', 8)) where user_id = old;
  elsif extensions.crypt(p_pin, s.pin_hash) <> s.pin_hash then
    update seats set fail_count = case when fail_count + 1 >= 5 then 0 else fail_count + 1 end,
                     locked_until = case when fail_count + 1 >= 5 then now() + interval '15 minutes' end
     where user_id = old;
    return json_build_object('ok', false, 'error', case when s.fail_count + 1 >= 5 then 'TERKUNCI' else 'PIN_SALAH' end,
                             'left', greatest(0, 4 - s.fail_count));
  end if;
  if old <> uid then
    if exists(select 1 from seats where user_id = uid) then raise exception 'SUDAH_PUNYA_KODE'; end if;
    update attempts set user_id = uid where user_id = old;        -- riwayat & skor ikut pindah
    update seats    set user_id = uid where user_id = old;
    delete from profiles where user_id = old;                      -- perangkat lama keluar
  end if;
  update seats set fail_count = 0, locked_until = null where user_id = uid;
  perform _set_session(uid, p_token);
  return json_build_object('ok', true, 'code', c);
end $$;

-- 6. Status peserta (sekarang mengembalikan nama)
create or replace function public.my_status(p_token uuid) returns json
language plpgsql security definer set search_path = public as $$
declare uid uuid := _me(p_token); v_code text; v_name text; v_used int; v_max int; r record;
begin
  for r in select id from attempts where user_id = uid and submitted_at is null
           and ends_at < now() - interval '30 seconds' loop
    perform _grade(r.id);
  end loop;
  select s.code, s.name, v.max_seats into v_code, v_name, v_max
    from seats s join vouchers v on v.code = s.code where s.user_id = uid;
  if v_code is not null then select count(*) into v_used from seats where code = v_code; end if;
  return json_build_object(
    'name', coalesce(v_name, (select email from auth.users where id = uid)),
    'code', v_code, 'used', v_used, 'max', v_max,
    'admin', exists(select 1 from admins where user_id = uid),
    'packages', coalesce((
      select json_agg(json_build_object(
        'id', p.id, 'title', p.title, 'minutes', p.minutes,
        'count', (select count(*) from questions q where q.package_id = p.id),
        'status', case when a.id is null then 'new'
                       when a.submitted_at is null then 'running'
                       else 'done' end,
        'total', a.total) order by p.id)
      from packages p left join attempts a on a.package_id = p.id and a.user_id = uid
      where p.published), '[]'::json));
end $$;

-- 7. Admin: daftar kode, lepas kursi, reset PIN
create or replace function public.admin_list_vouchers(p_token uuid) returns json
language plpgsql security definer set search_path = public as $$
begin
  perform _admin(p_token);
  return coalesce((
    select json_agg(json_build_object(
      'code', v.code, 'note', v.note, 'created_at', v.created_at, 'max', v.max_seats,
      'seats', (select coalesce(json_agg(json_build_object(
                  'name', s.name, 'joined_at', s.joined_at,
                  'locked', s.locked_until is not null and s.locked_until > now(),
                  'reset', s.pin_hash is null,
                  'done', (select count(*) from attempts a where a.user_id = s.user_id and a.submitted_at is not null)
                ) order by s.joined_at), '[]'::json)
                from seats s where s.code = v.code)
    ) order by v.created_at desc)
    from vouchers v), '[]'::json);
end $$;

create or replace function public.admin_remove_seat(p_token uuid, p_code text, p_name text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _admin(p_token);
  delete from seats where code = p_code and lower(name) = lower(p_name);
  if not found then raise exception 'KURSI_TIDAK_DITEMUKAN'; end if;
end $$;

create or replace function public.admin_reset_pin(p_token uuid, p_code text, p_name text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _admin(p_token);
  update seats set pin_hash = null, fail_count = 0, locked_until = null
   where code = p_code and lower(name) = lower(p_name);
  if not found then raise exception 'KURSI_TIDAK_DITEMUKAN'; end if;
end $$;

-- 8. Hak akses fungsi
revoke all on function public._norm_name(text), public._set_session(uuid, uuid) from public, anon, authenticated;
revoke all on function public.join_seat(uuid, text, text, text), public.login_seat(uuid, text, text, text),
  public.admin_remove_seat(uuid, text, text), public.admin_reset_pin(uuid, text, text) from public, anon;
grant execute on function public.join_seat(uuid, text, text, text), public.login_seat(uuid, text, text, text),
  public.my_status(uuid), public.admin_list_vouchers(uuid),
  public.admin_remove_seat(uuid, text, text), public.admin_reset_pin(uuid, text, text) to authenticated;
