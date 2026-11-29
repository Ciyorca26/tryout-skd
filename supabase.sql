-- =====================================================================
--  TRYOUT SKD CPNS — skema database Supabase
--  Jalankan seluruh file ini SEKALI di Supabase > SQL Editor > New query.
--  Isi: tabel, keamanan (RLS), fungsi RPC, dan 3 paket tryout
--  (paket 1 berisi 15 contoh soal untuk uji coba).
-- =====================================================================

-- ---------- TABEL ----------
create table if not exists public.vouchers(
  code        text primary key,
  max_seats   int  not null default 3,
  note        text,
  created_at  timestamptz not null default now()
);

create table if not exists public.seats(
  user_id    uuid primary key references auth.users(id) on delete cascade,
  code       text not null references public.vouchers(code) on delete cascade,
  email      text,
  joined_at  timestamptz not null default now()
);
create index if not exists seats_code_idx on public.seats(code);

create table if not exists public.profiles(
  user_id         uuid primary key references auth.users(id) on delete cascade,
  active_session  uuid,
  updated_at      timestamptz default now()
);

create table if not exists public.admins(
  user_id uuid primary key references auth.users(id) on delete cascade
);

create table if not exists public.packages(
  id         int primary key,
  title      text not null,
  minutes    int  not null default 100,
  published  boolean not null default false
);

create table if not exists public.questions(
  id           bigserial primary key,
  package_id   int not null references public.packages(id) on delete cascade,
  no           int not null,
  section      text not null check (section in ('TWK','TIU','TKP')),
  question     text not null,
  options      jsonb not null,          -- array 5 teks pilihan
  answer       int,                     -- TWK/TIU: indeks kunci 0-4
  weights      jsonb,                   -- TKP: array 5 bobot (1-5)
  explanation  text,
  unique(package_id, no)
);

create table if not exists public.attempts(
  id            uuid primary key default gen_random_uuid(),
  user_id       uuid not null references auth.users(id) on delete cascade,
  package_id    int  not null references public.packages(id) on delete cascade,
  started_at    timestamptz not null default now(),
  ends_at       timestamptz not null,
  submitted_at  timestamptz,
  answers       jsonb not null default '{}'::jsonb,
  score         jsonb,
  total         int,
  unique(user_id, package_id)           -- 1 akun = 1 kali per paket tryout
);

-- RLS aktif tanpa policy = tabel TIDAK bisa dibaca/ditulis langsung dari browser.
-- Semua akses lewat fungsi di bawah yang memeriksa hak akses.
alter table public.vouchers  enable row level security;
alter table public.seats     enable row level security;
alter table public.profiles  enable row level security;
alter table public.admins    enable row level security;
alter table public.packages  enable row level security;
alter table public.questions enable row level security;
alter table public.attempts  enable row level security;

-- ---------- FUNGSI INTERNAL ----------
-- Memastikan user login DAN sesi perangkat ini yang aktif (1 akun = 1 perangkat aktif)
create or replace function public._me(p_token uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); s uuid;
begin
  if uid is null then raise exception 'NOT_LOGGED_IN'; end if;
  select active_session into s from profiles where user_id = uid;
  if s is null or p_token is null or s <> p_token then raise exception 'SESSION_REPLACED'; end if;
  return uid;
end $$;

create or replace function public._admin(p_token uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare uid uuid := _me(p_token);
begin
  if not exists(select 1 from admins where user_id = uid) then raise exception 'BUKAN_ADMIN'; end if;
  return uid;
end $$;

-- Menilai satu attempt di server (kunci jawaban tidak pernah dikirim ke browser sebelum selesai)
create or replace function public._grade(p_attempt uuid) returns void
language plpgsql security definer set search_path = public as $$
declare a attempts; r record; v jsonb; ch int; twk int := 0; tiu int := 0; tkp int := 0;
begin
  select * into a from attempts where id = p_attempt for update;
  if not found or a.submitted_at is not null then return; end if;
  for r in select * from questions where package_id = a.package_id loop
    v := a.answers -> r.id::text;
    if v is null or jsonb_typeof(v) <> 'number' then continue; end if;
    ch := floor((v #>> '{}')::numeric)::int;
    if ch < 0 or ch > 4 then continue; end if;
    if r.section = 'TKP' then
      tkp := tkp + coalesce((r.weights ->> ch)::int, 0);
    elsif ch = r.answer then
      if r.section = 'TWK' then twk := twk + 5; else tiu := tiu + 5; end if;
    end if;
  end loop;
  update attempts
     set submitted_at = now(),
         score = jsonb_build_object('TWK', twk, 'TIU', tiu, 'TKP', tkp),
         total = twk + tiu + tkp
   where id = p_attempt;
end $$;

-- Mengganti seluruh soal satu paket dari array JSON
create or replace function public._import_questions(p_package int, p_items jsonb) returns int
language plpgsql security definer set search_path = public as $$
declare it jsonb; i int := 0; sec text; ans int; w jsonb; opts jsonb;
begin
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'FORMAT: isi harus berupa daftar soal [ ... ]';
  end if;
  if exists(select 1 from attempts where package_id = p_package) then
    raise exception 'SUDAH_ADA_PESERTA';
  end if;
  delete from questions where package_id = p_package;
  for it in select value from jsonb_array_elements(p_items) loop
    i := i + 1;
    sec  := upper(coalesce(it ->> 'section', ''));
    opts := it -> 'options';
    if sec not in ('TWK','TIU','TKP') then raise exception 'FORMAT: soal % — section harus TWK, TIU, atau TKP', i; end if;
    if coalesce(it ->> 'question', '') = '' then raise exception 'FORMAT: soal % — teks soal kosong', i; end if;
    if jsonb_typeof(opts) is distinct from 'array' or jsonb_array_length(opts) <> 5 then
      raise exception 'FORMAT: soal % — options harus berisi tepat 5 pilihan', i;
    end if;
    ans := null; w := null;
    if sec = 'TKP' then
      w := it -> 'weights';
      if jsonb_typeof(w) is distinct from 'array' or jsonb_array_length(w) <> 5
         or exists(select 1 from jsonb_array_elements(w) e
                   where jsonb_typeof(e) <> 'number' or (e #>> '{}') not in ('1','2','3','4','5')) then
        raise exception 'FORMAT: soal % (TKP) — weights harus 5 angka 1-5', i;
      end if;
    else
      if jsonb_typeof(it -> 'answer') = 'number' then ans := (it ->> 'answer')::int;
      elsif jsonb_typeof(it -> 'answer') = 'string' and length(it ->> 'answer') = 1 then
        ans := position(upper(it ->> 'answer') in 'ABCDE') - 1;
      else ans := -1; end if;
      if ans < 0 or ans > 4 then raise exception 'FORMAT: soal % — answer harus huruf A-E', i; end if;
    end if;
    insert into questions(package_id, no, section, question, options, answer, weights, explanation)
    values (p_package, i, sec, it ->> 'question', opts, ans, w, it ->> 'explanation');
  end loop;
  return i;
end $$;

-- ---------- FUNGSI UNTUK PESERTA ----------
create or replace function public.claim_session(p_token uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'NOT_LOGGED_IN'; end if;
  if p_token is null then raise exception 'TOKEN_KOSONG'; end if;
  insert into profiles(user_id, active_session, updated_at) values (auth.uid(), p_token, now())
  on conflict (user_id) do update set active_session = excluded.active_session, updated_at = now();
end $$;

create or replace function public.my_status(p_token uuid) returns json
language plpgsql security definer set search_path = public as $$
declare uid uuid := _me(p_token); v_code text; v_used int; v_max int; r record;
begin
  -- nilai otomatis attempt yang waktunya sudah habis
  for r in select id from attempts where user_id = uid and submitted_at is null
           and ends_at < now() - interval '30 seconds' loop
    perform _grade(r.id);
  end loop;
  select s.code, v.max_seats into v_code, v_max from seats s join vouchers v on v.code = s.code where s.user_id = uid;
  if v_code is not null then select count(*) into v_used from seats where code = v_code; end if;
  return json_build_object(
    'email', (select email from auth.users where id = uid),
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

create or replace function public.redeem_voucher(p_token uuid, p_code text) returns json
language plpgsql security definer set search_path = public as $$
declare uid uuid := _me(p_token); v vouchers; n int; c text := upper(trim(coalesce(p_code, '')));
begin
  if exists(select 1 from seats where user_id = uid) then raise exception 'SUDAH_PUNYA_KODE'; end if;
  select * into v from vouchers where code = c for update;   -- kunci baris: cegah rebutan kursi
  if not found then raise exception 'KODE_TIDAK_VALID'; end if;
  select count(*) into n from seats where code = c;
  if n >= v.max_seats then raise exception 'KODE_PENUH'; end if;
  insert into seats(user_id, code, email) values (uid, c, (select email from auth.users where id = uid));
  return json_build_object('code', c, 'used', n + 1, 'max', v.max_seats);
end $$;

create or replace function public.start_attempt(p_token uuid, p_package int) returns json
language plpgsql security definer set search_path = public as $$
declare uid uuid := _me(p_token); a attempts; p packages;
begin
  if not exists(select 1 from seats where user_id = uid) then raise exception 'BELUM_PUNYA_AKSES'; end if;
  select * into p from packages where id = p_package and published;
  if not found then raise exception 'PAKET_TIDAK_ADA'; end if;
  if not exists(select 1 from questions where package_id = p_package) then raise exception 'PAKET_KOSONG'; end if;
  select * into a from attempts where user_id = uid and package_id = p_package;
  if found and (a.submitted_at is not null or a.ends_at < now()) then raise exception 'SUDAH_DIKERJAKAN'; end if;
  if not found then
    insert into attempts(user_id, package_id, ends_at)
    values (uid, p_package, now() + make_interval(mins => p.minutes)) returning * into a;
  end if;
  return json_build_object(
    'attempt', a.id, 'package', p.id, 'title', p.title, 'ends_at', a.ends_at, 'now', now(), 'answers', a.answers,
    'questions', (select json_agg(json_build_object('id', q.id, 'no', q.no, 'section', q.section,
                                                    'question', q.question, 'options', q.options) order by q.no)
                  from questions q where q.package_id = p_package));
end $$;

create or replace function public.save_answers(p_token uuid, p_attempt uuid, p_answers jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare uid uuid := _me(p_token); a attempts;
begin
  select * into a from attempts where id = p_attempt and user_id = uid for update;
  if not found then raise exception 'ATTEMPT_TIDAK_ADA'; end if;
  if a.submitted_at is not null or now() > a.ends_at + interval '30 seconds' then raise exception 'WAKTU_HABIS'; end if;
  if jsonb_typeof(p_answers) is distinct from 'object' then raise exception 'FORMAT_JAWABAN'; end if;
  update attempts set answers = p_answers where id = p_attempt;
end $$;

create or replace function public.submit_attempt(p_token uuid, p_attempt uuid, p_answers jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare uid uuid := _me(p_token); a attempts;
begin
  select * into a from attempts where id = p_attempt and user_id = uid for update;
  if not found then raise exception 'ATTEMPT_TIDAK_ADA'; end if;
  if a.submitted_at is null and now() <= a.ends_at + interval '30 seconds'
     and jsonb_typeof(p_answers) = 'object' then
    update attempts set answers = p_answers where id = p_attempt;
  end if;
  perform _grade(p_attempt);
end $$;

create or replace function public.get_result(p_token uuid, p_package int) returns json
language plpgsql security definer set search_path = public as $$
declare uid uuid := _me(p_token); a attempts;
begin
  select * into a from attempts where user_id = uid and package_id = p_package;
  if not found then raise exception 'ATTEMPT_TIDAK_ADA'; end if;
  if a.submitted_at is null then
    if now() <= a.ends_at + interval '30 seconds' then raise exception 'BELUM_SELESAI'; end if;
    perform _grade(a.id);
    select * into a from attempts where id = a.id;
  end if;
  return json_build_object(
    'title', (select title from packages where id = p_package),
    'score', a.score, 'total', a.total, 'submitted_at', a.submitted_at,
    'max', (select json_object_agg(section, n * 5)
              from (select section, count(*) n from questions where package_id = p_package group by section) s),
    'items', (select json_agg(json_build_object(
                'no', q.no, 'section', q.section, 'question', q.question, 'options', q.options,
                'answer', q.answer, 'weights', q.weights, 'explanation', q.explanation,
                'chosen', a.answers -> q.id::text) order by q.no)
              from questions q where q.package_id = p_package));
end $$;

-- ---------- FUNGSI UNTUK ADMIN ----------
create or replace function public.admin_create_vouchers(p_token uuid, p_n int, p_note text) returns json
language plpgsql security definer set search_path = public as $$
declare i int; j int; c text; u bytea; out text[] := '{}';
        alpha text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
begin
  perform _admin(p_token);
  if p_n is null or p_n < 1 or p_n > 100 then raise exception 'JUMLAH_1_100'; end if;
  for i in 1..p_n loop
    loop
      u := uuid_send(gen_random_uuid());
      c := 'TO-';
      for j in 0..6 loop c := c || substr(alpha, 1 + get_byte(u, j) % length(alpha), 1); end loop;
      exit when not exists(select 1 from vouchers where code = c);
    end loop;
    insert into vouchers(code, note) values (c, nullif(trim(p_note), ''));
    out := out || c;
  end loop;
  return to_json(out);
end $$;

create or replace function public.admin_list_vouchers(p_token uuid) returns json
language plpgsql security definer set search_path = public as $$
begin
  perform _admin(p_token);
  return coalesce((
    select json_agg(json_build_object(
      'code', v.code, 'note', v.note, 'created_at', v.created_at, 'max', v.max_seats,
      'seats', (select coalesce(json_agg(json_build_object(
                  'email', s.email, 'joined_at', s.joined_at,
                  'done', (select count(*) from attempts a where a.user_id = s.user_id and a.submitted_at is not null)
                ) order by s.joined_at), '[]'::json)
                from seats s where s.code = v.code)
    ) order by v.created_at desc)
    from vouchers v), '[]'::json);
end $$;

create or replace function public.admin_remove_seat(p_token uuid, p_code text, p_email text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _admin(p_token);
  delete from seats where code = p_code and email = p_email;
  if not found then raise exception 'KURSI_TIDAK_DITEMUKAN'; end if;
end $$;

create or replace function public.admin_packages(p_token uuid) returns json
language plpgsql security definer set search_path = public as $$
begin
  perform _admin(p_token);
  return coalesce((select json_agg(json_build_object(
      'id', p.id, 'title', p.title, 'minutes', p.minutes, 'published', p.published,
      'count', (select count(*) from questions q where q.package_id = p.id),
      'attempts', (select count(*) from attempts a where a.package_id = p.id)) order by p.id)
    from packages p), '[]'::json);
end $$;

create or replace function public.admin_save_package(p_token uuid, p_id int, p_title text, p_minutes int, p_published boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _admin(p_token);
  if p_id is null or p_id < 1 then raise exception 'ID_PAKET_TIDAK_VALID'; end if;
  insert into packages(id, title, minutes, published)
  values (p_id, coalesce(nullif(trim(p_title), ''), 'Tryout ' || p_id), greatest(1, coalesce(p_minutes, 100)), coalesce(p_published, false))
  on conflict (id) do update set title = excluded.title, minutes = excluded.minutes, published = excluded.published;
end $$;

create or replace function public.admin_import_questions(p_token uuid, p_package int, p_items jsonb) returns int
language plpgsql security definer set search_path = public as $$
begin
  perform _admin(p_token);
  if not exists(select 1 from packages where id = p_package) then raise exception 'PAKET_TIDAK_ADA'; end if;
  return _import_questions(p_package, p_items);
end $$;

-- ---------- HAK AKSES FUNGSI ----------
revoke all on function public._me(uuid), public._admin(uuid), public._grade(uuid),
  public._import_questions(int, jsonb) from public, anon, authenticated;

revoke all on function
  public.claim_session(uuid), public.my_status(uuid), public.redeem_voucher(uuid, text),
  public.start_attempt(uuid, int), public.save_answers(uuid, uuid, jsonb),
  public.submit_attempt(uuid, uuid, jsonb), public.get_result(uuid, int),
  public.admin_create_vouchers(uuid, int, text), public.admin_list_vouchers(uuid),
  public.admin_remove_seat(uuid, text, text), public.admin_packages(uuid),
  public.admin_save_package(uuid, int, text, int, boolean), public.admin_import_questions(uuid, int, jsonb)
from public, anon;

grant execute on function
  public.claim_session(uuid), public.my_status(uuid), public.redeem_voucher(uuid, text),
  public.start_attempt(uuid, int), public.save_answers(uuid, uuid, jsonb),
  public.submit_attempt(uuid, uuid, jsonb), public.get_result(uuid, int),
  public.admin_create_vouchers(uuid, int, text), public.admin_list_vouchers(uuid),
  public.admin_remove_seat(uuid, text, text), public.admin_packages(uuid),
  public.admin_save_package(uuid, int, text, int, boolean), public.admin_import_questions(uuid, int, jsonb)
to authenticated;

-- ---------- DATA AWAL ----------
insert into packages(id, title, minutes, published) values
  (1, 'Tryout 1', 14, true),
  (2, 'Tryout 2', 100, false),
  (3, 'Tryout 3', 100, false)
on conflict (id) do nothing;

-- 15 contoh soal di Tryout 1 (ganti lewat halaman admin setelah soal aslimu siap)
select public._import_questions(1, $json$[
{"section":"TWK","question":"Lambang yang melambangkan sila keempat Pancasila adalah …","options":["Bintang","Rantai","Pohon beringin","Kepala banteng","Padi dan kapas"],"answer":"D","explanation":"Sila 1 bintang, sila 2 rantai, sila 3 pohon beringin, sila 4 kepala banteng, sila 5 padi dan kapas."},
{"section":"TWK","question":"UUD NRI Tahun 1945 telah mengalami amandemen sebanyak …","options":["Dua kali","Tiga kali","Empat kali","Lima kali","Enam kali"],"answer":"C","explanation":"UUD 1945 diamandemen empat kali oleh MPR, yaitu pada 1999, 2000, 2001, dan 2002."},
{"section":"TWK","question":"Ikrar Sumpah Pemuda dihasilkan dalam …","options":["Kongres Pemuda I tahun 1926","Kongres Pemuda II tahun 1928","Sidang BPUPKI tahun 1945","Kongres Jong Java tahun 1918","Rapat Budi Utomo tahun 1908"],"answer":"B","explanation":"Sumpah Pemuda diikrarkan pada 28 Oktober 1928 sebagai hasil Kongres Pemuda II di Batavia."},
{"section":"TWK","question":"\"Bumi dan air dan kekayaan alam yang terkandung di dalamnya dikuasai oleh negara dan dipergunakan untuk sebesar-besar kemakmuran rakyat.\" Bunyi tersebut terdapat dalam UUD 1945 …","options":["Pasal 27 ayat (2)","Pasal 28 ayat (1)","Pasal 31 ayat (3)","Pasal 33 ayat (3)","Pasal 34 ayat (1)"],"answer":"D","explanation":"Kalimat tersebut adalah bunyi Pasal 33 ayat (3), bagian dari bab Perekonomian Nasional dan Kesejahteraan Sosial."},
{"section":"TWK","question":"Manakah kata berikut yang baku menurut KBBI?","options":["Apotik","Praktek","Sistim","Kualitas","Nasehat"],"answer":"D","explanation":"Bentuk bakunya: apotek, praktik, sistem, kualitas, nasihat. Hanya \"kualitas\" yang ditulis dalam bentuk baku."},
{"section":"TIU","question":"Lanjutkan deret berikut:\n2, 5, 11, 23, 47, …","options":["93","94","95","96","97"],"answer":"C","explanation":"Polanya: dikali 2 lalu ditambah 1. 47 × 2 + 1 = 95."},
{"section":"TIU","question":"DOKTER : STETOSKOP = …","options":["Petani : Sawah","Penulis : Pena","Guru : Murid","Pilot : Bandara","Koki : Restoran"],"answer":"B","explanation":"Hubungannya profesi dengan alat kerjanya. Penulis bekerja memakai pena. Sawah, bandara, dan restoran adalah tempat, murid adalah orang yang dilayani."},
{"section":"TIU","question":"Semua pegawai yang disiplin mendapat bonus.\nSebagian pegawai kantor A disiplin.\nKesimpulan yang tepat adalah …","options":["Semua pegawai kantor A mendapat bonus","Sebagian pegawai kantor A mendapat bonus","Semua pegawai yang mendapat bonus bekerja di kantor A","Sebagian pegawai kantor A tidak disiplin","Tidak dapat ditarik kesimpulan"],"answer":"B","explanation":"Pegawai kantor A yang disiplin pasti mendapat bonus, jadi minimal sebagian pegawai kantor A mendapat bonus. Opsi D belum tentu benar karena bisa saja semuanya disiplin."},
{"section":"TIU","question":"Hasil dari 25% × 480 + ⅓ × 210 adalah …","options":["170","180","190","200","210"],"answer":"C","explanation":"25% × 480 = 120 dan ⅓ × 210 = 70. Jumlahnya 120 + 70 = 190."},
{"section":"TIU","question":"Andi dapat menyelesaikan sebuah pekerjaan dalam 6 hari, sedangkan Budi dalam 12 hari. Jika dikerjakan bersama, pekerjaan itu selesai dalam …","options":["3 hari","4 hari","5 hari","8 hari","9 hari"],"answer":"B","explanation":"Kecepatan per hari: 1/6 + 1/12 = 3/12 = 1/4. Jadi selesai dalam 4 hari."},
{"section":"TKP","question":"Rekan kerja meminta bantuan Anda, padahal Anda sedang mengejar tugas yang tenggatnya hari ini. Sikap Anda …","options":["Menyampaikan kondisi saya dan menawarkan bantuan setelah tugas selesai","Menolak karena sedang sibuk","Menanyakan seberapa mendesak; jika mendesak saya bantu sebentar tanpa mengorbankan tenggat, jika tidak saya jadwalkan setelahnya","Langsung membantu dan meninggalkan tugas saya","Menyarankan dia bertanya ke rekan lain"],"weights":[4,1,5,2,3],"explanation":"Nilai tertinggi untuk sikap yang tetap bertanggung jawab pada tugas sendiri sambil membangun kerja sama (jejaring kerja)."},
{"section":"TKP","question":"Lima menit sebelum loket pelayanan tutup, seorang warga datang dengan berkas lengkap. Sikap Anda …","options":["Melayani dengan ramah hingga selesai","Menerima berkas dan berjanji memprosesnya besok pagi","Menolak karena loket hampir tutup","Melayani sambil menyampaikan bahwa seharusnya ia datang lebih awal","Meminta warga datang lagi besok"],"weights":[5,4,1,3,2],"explanation":"Aspek pelayanan publik: selama masih jam layanan, warga berhak dilayani dengan ramah dan tuntas."},
{"section":"TKP","question":"Kantor Anda mulai memakai aplikasi baru yang belum Anda kuasai. Sikap Anda …","options":["Menunggu sampai ada pelatihan resmi","Mempelajari panduannya dan bertanya kepada rekan yang sudah menguasai","Tetap memakai cara lama","Mencoba memakainya sendiri sedikit demi sedikit","Mempelajari fitur yang saya butuhkan saja"],"weights":[2,5,1,4,3],"explanation":"Aspek teknologi informasi: proaktif belajar dan memanfaatkan sumber yang ada agar cepat menguasai."},
{"section":"TKP","question":"Di grup WhatsApp keluarga ada pesan yang mengajak membenci kelompok tertentu. Sikap Anda …","options":["Keluar dari grup","Mengingatkan dengan sopan bahwa pesan itu memecah belah dan melaporkannya bila perlu","Menegur pengirim secara pribadi","Membiarkannya saja","Ikut meneruskan pesan tersebut"],"weights":[3,5,4,2,1],"explanation":"Aspek anti-radikalisme: aktif mencegah penyebaran ujaran kebencian dengan cara yang santun."},
{"section":"TKP","question":"Atasan memberi Anda tugas di luar pekerjaan rutin. Sikap Anda …","options":["Menerima dan mengerjakannya sesuai pemahaman saya","Menolak karena bukan bidang saya","Menerima, tetapi meminta rekan yang lebih paham mengerjakannya","Menerima, mengerjakan dengan sungguh-sungguh, dan bertanya bila ada yang belum jelas","Mengerjakannya seadanya"],"weights":[4,1,3,5,2],"explanation":"Aspek profesionalisme: bertanggung jawab atas tugas dan memastikan hasilnya sesuai harapan."}
]$json$::jsonb)
where not exists (select 1 from public.questions where package_id = 1);

-- =====================================================================
--  BAGIAN 2: login peserta kode + nama + PIN (sama dengan update-login-pin.sql)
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
